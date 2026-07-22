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

## Curator layer — W2 (PORT-ONLY; added 2026-07-21)

The curator layer (`CuratorRegistry`, `vaults/CuratorVault`, `CuratorVaultFactory`) has **no Rust /
CosmWasm analogue** — it is the deployment-vault honey-pot model
(`docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md`, HP-N rulings; protocol-owner rulings 2026-07-12..21).
Parity audits MUST NOT flag any of it as drift or missing-Rust. `.qnt` specs are intentionally NOT
extended for it (PORT-ONLY per docs/W2-SCAFFOLD.md N4). Entries below in the
*what looks wrong → why intentional → source* shape.

- **`CuratorRegistry` has no Rust counterpart, and its bond-curve / slash-cap / bucket-width are code
  constants with no setters.** → PORT-ONLY economic organ: listing + bond→AUM-cap curve (20%→5% linear
  over 90d clean record, slash resets the ramp), trailing-realized-payment 0.5% buckets, and 10%-of-bond
  per-incident slash routed through the RevenueDistributor. The absence of admin setters is deliberate
  (no lever to strand or free-ride a curator's bond — `specs/CAPITAL_LOSS_SURFACE.md` HP-A1/A2).
  → Source: HP-5/7/8/25/27/29/37c; `docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md` §A11.

- **`CuratorVault` looks like copied MetaMorpho / Morpho Blue code.** → It is a *reimplementation from
  the SHAPE description only* (`docs/CURATOR-LAYER-MAPPING.md`, "reimplement-don't-fork"), NOT forked GPL
  code: ERC-4626 over venue-address-keyed wrappers, non-transferable shares (house rule), virtual-share
  inflation defense via decimals offset (no dead-deposit seed), net-zero reallocate, gains-only
  standardized profit tracker (zeroFloorSub — no charge on loss), permissionless `settleProtocolPayment`,
  CDT buffer, in-place `serveRedemption` swap. → Source: HP-3/11/30/34/38c; CURATOR-LAYER-MAPPING adopted
  shapes.

- **`CuratorVaultFactory` is a bare CREATE2 factory that deploys `new CuratorVault` directly — it does
  NOT mint proxies and does NOT run the funded conformance probe that `DeploymentVaultFactory` runs.**
  → `CuratorVault` is CONSTRUCTOR-based and fully immutable (no `initialize`, no proxy, no UUPS/clone,
  no upgrade path); CREATE2 fixes the creation bytecode so every instance is byte-identical to the
  audited template. There is no post-deploy state to probe, so constructor-immutability + the template
  audit cover what the DeploymentVault probe covers for its *upgradeable proxies*. `isFactoryVault` is a
  deliberate ALIAS of `isCuratorVault` so `CuratorRegistry`'s committed `IFactoryView` gate points at
  THIS factory (curator vaults are constructor-based; the clone/UUPS `DeploymentVaultFactory` shape does
  not fit — scaffold-consistent resolution, docs/W2-SCAFFOLD.md M2). Do NOT flag the "missing probe" or
  the alias as an inconsistency with `DeploymentVaultFactory`. → Source: HP-52 template model; W2-SCAFFOLD.

- **`Cdp.avoidanceRateSource` / `IAvoidanceRateSource` is a settable seam that is unwired
  (`address(0)`) and falls back to the config base rate; and W1 DELETED the CreditPriceController +
  CdtOracle, the under-peg rate bump, and the interest *destination* logic.** → These are the
  W1 rate-machinery removals under HP-1 + HP-19 (repay-remint arb floor replaces the redemption/CPC peg
  mechanism; the redemption queue manages liquidity *timing* only). The `IAvoidanceRateSource` seam is
  the intentional hand-off point for the W3 redemption engine's lowest-bucket AUM-weighted avoidance
  rate (HP-35b); a config-fallback stub is by design until W3 ships. Do NOT flag the removed CPC/CdtOracle
  as missing-Rust, nor the unwired seam as a dead/incomplete path. → Source: HP-1/19/35b;
  `docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md` §7 + W1/W3 workstream rows; branch
  `feat/remove-redemption-pricing` removal-scope inventory.

## Curator layer — W3 (PORT-ONLY; added 2026-07-21)

The redemption engine, the avoidance-rate source, and the LQ cross-asset profile system — all
**no Rust / CosmWasm analogue** (honey-pot redesign, `docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md`
§A9/§A11). Parity audits MUST NOT flag as drift. Same *what looks wrong → why intentional → source*
shape.

- **`RedemptionEngine` has no Rust counterpart; it can `slash` vaults and sizes each `serveRedemption`'s
  `cdtIn` to the vault's own `instantLiquidity()` report.** → PORT-ONLY fast-lane lender liquidity
  (HP-3/6/8/25/38c). It walks the registry buckets ASCENDING (lowest realized-payment first), pro-rata by
  AUM within each 0.5% bucket, bounded (MAX_WALK=32). CDT-sizing is load-bearing: `serveRedemption` pulls
  the FULL `cdtIn` but serves only up to instant liquidity, so `cdtIn == usdcRequested == min(remaining,
  instantLiquidity, proRata)`; `served < requested` means the vault over-reported and is SLASHED for the
  shortfall (the walk only reaches below-market vaults first ⇒ HP-8 conjunctive condition holds by
  position). Unserved remainder opens a seniority claim cranked by permissionless `fulfillClaim`. Do NOT
  flag the slash-on-under-serve, the full-cdtIn pull, or the v1 keeper-cranked seniority as bugs.
  → Source: HP-3/6/8/25/38c; §A9.

- **`CuratorRegistry.avoidanceRate()` is now wired (was the W2 config-fallback stub) and returns STORED
  state that never reverts; it holds-last when the discovery set is empty.** → It implements
  `IAvoidanceRateSource` (HP-35/35b): the AUM-weighted `realizedRate` of the redemption-EXPOSED members of
  the lowest non-empty 0.5% bucket, refreshed on bucket mutations via an O(1) `_minNonEmptyBucket` hint;
  seeded to a 1% genesis constant (§A11). A stored read is deliberately non-reverting so Cdp's
  hard-revert-on-wired-broken seam is safe; CDT-denominated vaults are excluded via `redemptionExposed[]`
  (an `asset()==cdt` probe at `list()`). Do NOT flag the non-reverting view or the CDT-vault exclusion.
  → Source: HP-35/35b; §A11.

- **`CuratorVault.settleProtocolPayment` force-converts the deposit-asset payment to CDT through the public
  `transmute()` path (paying the HP-13 utilization fee) rather than a fee-exempt vault rail.** → OWNER
  RULING 2026-07-21: payment is not allowed in any asset but CDT; a vault must convert, and the conversion
  cost reducing the recorded CDT IS the intended "reduced realized margin ⇒ moves up the redemption queue"
  penalty. A CDT vault (`asset()==cdt`) records directly. Do NOT flag the fee as a leak, nor propose a
  fee-exempt conversion rail (the fee is the mechanism). → Source: owner ruling; supersedes the M2 W4-defer
  NatSpec note.

- **`LqProfileRegistry` is a standalone, unconsumed contract with an `ILqPot` seam that may be
  `address(0)`.** → PORT-ONLY LQ cross-asset profile infrastructure (HP-50/51/52/52b/53), a faithful port
  of `specs/quint/solidity_lift/lq_profiles.qnt` gated by the HP-54 gas profiling (C=32 confirmed). It is
  STANDALONE by design in W3 — the transmuter/LiqQueue consumer wiring is W6 — so the escrow-pot seam is
  intentionally settable-but-zero and there is no live caller yet. Its never-overstate safety is proven by
  the 10 Foundry invariants mirroring the Quint model. Do NOT flag it as dead code or the zero pot seam as
  an incomplete wire. → Source: HP-50/51/52/52b/53/54; §A9/§A11; `docs/HP54-GAS-REPORT.md`.
