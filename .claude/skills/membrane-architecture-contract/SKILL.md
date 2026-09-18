---
name: membrane-architecture-contract
description: >-
  The architectural contract for the membrane-solidity protocol — the organ
  map, cross-organ wiring/auth graph, load-bearing design decisions WITH their
  rationale and canonical doc, the invariant system, and the known-weak points.
  Load this when you need to know WHAT a contract does, WHO is allowed to call
  it, WHOM it calls, or WHY the system is shaped the way it is — before touching
  any contract. Concrete triggers: "what does <Organ> do / who calls it", "how
  are the contracts wired", "is this call authorized", "what invariant covers
  this", "why does the bad-debt cascade / Transmuter PSM / oracle work this
  way", "is CDT pegged or floating", "which contracts are dead / not deployed",
  "what is the frozen core", onboarding to the codebase, scoping an audit or a
  change, or orienting before editing Cdp/Transmuter/LiquidationEngine/LtvDisco/
  RevenueDistributor/Oracle. This is the map, not the turn-by-turn: it does not
  teach porting mechanics or DeFi math.
---

# Membrane Architecture Contract

The load-bearing map of `membrane-solidity`: 22 production contracts + libs that
port a CosmWasm/Rust CDP-stablecoin protocol (Membrane) to Solidity. Use it to
answer "what / who-calls / whom-does-it-call / what-auth-gate / why" before you
read or change anything.

**All facts here were verified against the working tree as of 2026-07-08** (repo
dirty: **244 tracked files changed vs HEAD `04ba404`** — the bad-debt-waterfall
WIP, per `git diff --stat` — plus ~229 untracked paths, ~473 total; see
`membrane-launch-campaign` §1 / lines 85-89 for the canonical WIP-size
decomposition). Volatile numbers are date-stamped; re-verify via the commands in
**Provenance and maintenance** at the bottom.

## When NOT to use this skill

- **CosmWasm→Solidity translation rules, PORT-ONLY surfaces, Rust source-of-truth
  policy, parity discipline** → `membrane-port-semantics`.
- **The DeFi/mechanism-design theory** (CDP math, Liquity pool math, PSM, TWAP,
  PD control, sovereign-currency float as a discipline) → `membrane-defi-reference`.
- **How a change is classified/gated/merged; the non-negotiables** →
  `membrane-change-control`.
- **The EIP-170 size fight, mainnet checklist A–J, landing the WIP** →
  `membrane-launch-campaign`.
- **Security-audit method + the "Debug finds" log** → `evm-defi-audit`.
- **The L0–L8 verification stack and "verified enough"** → `formal-verification`.

This skill is the *what and why*. Those siblings are the *how*.

---

## 0. Orientation — read these first

| Doc-of-record | What it is canonical for |
|---|---|
| `audit/artifacts-2026-07/02-SYSTEM-MAP.md` | 22-contract/11-lib inventory + call graph (2026-07-05). This skill adapts + re-verifies it. |
| `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md` | Register of intentional drift. **Read before flagging anything as a bug.** |
| `specs/BAD_DEBT_WATERFALL.md` | Canonical bad-debt cascade design. |
| `specs/AUTONOMOUS_COLLATERAL.md` | Onboarding, frozen-core (§9), deployment vaults (§11). |
| `specs/CAPITAL_LOSS_SURFACE.md` | The capital-loss row-before-handler discipline (see `membrane-change-control`). |
| `specs/SOLIDITY_PORT_GUIDE.md` | Runtime-invariant scaffolding + policy mapping. |
| `script/DeployFullSystem.s.sol` | The authoritative wiring graph — the deploy is the spec for "who points at whom". |

The single most reliable source for **current wiring** is `DeployFullSystem.s.sol`:
its `_wire()` and `_assertConformance()` encode every cross-organ pointer and the
constructor cycle-breaks. When a wiring claim here and the deploy script disagree,
**the deploy script wins** — re-verify and fix this skill.

---

## 1. The organ map

### 1a. What actually gets deployed

`script/DeployFullSystem.s.sol` deploys **20 protocol organs** (plus 2 placeholder
tokens CDT/MBRN). "Organ" = a stateful contract in the live deployment. The 20:
Oracle, TwalOracle, Collateral, FounderRevenue, RevenueDistributor, SystemDiscounts,
Debt, Cdp, Auction, LiqQueue, LiquidationEngine, `UniswapV3SellWallRouter` (deployed
only when `UNISWAP_V3_SWAP_ROUTER` env is set), PointsSystem, Vesting, Staking,
Governance, LtvDisco, Acquisition, Transmuter, CapController
(`DeployFullSystem.s.sol` `run()` + `_log()`).

**Two production contracts are NOT in the launch deploy** as of 2026-07-08 — they
belong to the monetary end-state / CDT-oracle layer and are wired only in tests:
`CdtOracle.sol` and `CreditPriceController.sol` (verified: `grep 'new CreditPriceController' script/` → none; only `test/`). Treat them as *shipped but not-yet-wired*, not as live organs. See §5 (peg→float) and §6 (known-weak).

### 1b. CDP core — the heart

**Cdp.sol** (~4,384 LOC, ~28 ext fns — the largest, most-audited organ). The
position ledger: per-user collateral deposit/withdraw, borrow/repay, the
liquidation entrypoint, and the bad-debt cascade orchestrator (`_absorbBadDebt`).
Key state: position map, per-asset supply caps, sell-wall router pointer, the
PORT-ONLY `positionOperator` mapping. Calls `Collateral` (LTV/onboarding), `Debt`
(mint/burn/accrue), `SystemDiscounts` (rate discount), `Oracle` (via the minimal
`IOracleMin` interface, not a direct import, to keep tests mock-friendly), and the
cross-organ surfaces `LtvDisco`/`Transmuter`/`LiquidationEngine`/`RevenueDistributor`
via `interfaces/IPhaseD.sol`. Auth: two-role owner/governance (`MembraneAccessControl`);
withdraw/increaseDebt gated by `_authorizedFor` (owner **or** an approved
`positionOperator`).

**Collateral.sol** (~442 LOC) — per-asset registry (`AssetParams` keyed by `denom`).
Two onboarding paths with distinct gates: `addAssetAtInstantiate` is **owner-only**
(genesis, callable while no assets exist); `maybeOnboard` is **Disco-only** (`onlyDisco`),
the permissionless 90-day autonomous window (`ONBOARDING_WINDOW_DURATION = 90 days`).
Implements `currentMaxLTV` by reading `LtvDisco.queryAverageLTV`; falls back to
`temp_ltv` when `discoOracle == address(0)`. Called by Cdp (solvency/borrow gating)
and LtvDisco (`_bootstrapAsset` → `maybeOnboard`).

**Debt.sol** (~392 LOC, 8 ext fns) — the system-wide CDT debt ledger: `Basket`
(cdt_minted, pending_revenue, debt_cap, base_interest_rate, circuit_breaker) plus a
daily `BorrowWindow` quota. **Sole CDT minter.** Every state-mutating entrypoint
(`accrueInterest`, `mintBorrow`, `takeRevenue`, …) is `onlyCdp`-gated; these are
deliberately NOT `nonReentrant` because the CDP cascade re-enters and a guard would
deadlock it. `auctionContract` is the only address allowed to call
`burnAgainstBadDebt`. Holds CDT `MINTER_ROLE` and `BURNER_ROLE`; Cdp/LiqQueue/RevDist also hold `BURNER_ROLE`.

### 1c. Liquidation

**LiquidationEngine.sol** (~1,971 LOC, ~16 ext fns) — collapses the Rust 9-step
SubMsg-reply liquidation chain into ONE synchronous call `liquidate(positionId, owner)`
→ `_step1…_step9`. Reads position state through `ILiquidationPositionView` (implemented
by Cdp), sells collateral via `UniswapV3SellWallRouter`, routes the residual to a
bad-debt sink. In the launch wiring `badDebtSink = feeExtractor = positionView = Cdp`,
`debtAuction = address(0)` (intentionally unwired — see §4), `transmuterAssign = Transmuter`.
Auth: owner/governance for config; `liquidate(positionId, owner, caller)` is
**Cdp-only** (`onlyCdp`: `msg.sender == address(positionView)`, fails closed while
unwired — change-control N12, 2026-09-17; the user-facing entrypoint with the
solvency gate is `Cdp.liquidate`, which forwards the real keeper as `caller`).
Permissionless by design, registered in `scripts/unguarded-mutators.json`:
`setInstantLiquidationMode` (self-keyed) and `clearRecoveredTimer`. **No runtime
`_checkInvariants` hook** (predicates run only from the Foundry handler).

**LiqQueue.sol** (~1,394 LOC, 8 ext fns) — a Liquity-style per-asset premium-priority
bid queue; pro-rata payouts via O(1) scalable `product`/`sum` snapshots (no walking
`bids[]`). Auth: `liquidate()` gated to `msg.sender == positionsContract`, which is
wired to the **LiquidationEngine** (NOT the CDP — see `_wire`: `s.liqQueue.initialize(address(s.engine))`).
Called only by the engine's `_step4`.

**Auction.sol** (~1,393 LOC, ~27 ext fns) — two auction types: per-asset fee auctions
and a singleton MBRN-sale for bad debt (sells Disco's *existing* MBRN holdings for
CDT — **no MBRN is minted**). On termination calls back Cdp's shortfall handler and
Disco's MBRN sink. In launch wiring `sendToStakers=false`, `stakingContract=0` (kept
asymmetric to avoid the Auction↔Staking constructor cycle).

### 1d. Stablecoin engine

**Transmuter.sol** (~2,900 LOC, ~25 ext fns) — the PSM (peg-stability module):
per-asset junior/senior tranche vaults, 1:1 CDT↔paired-asset swap (`transmute()`),
a manager subsystem with a 14d+2d fee-change window, and a senior-haircut snapshot
ledger with FIFO refill (`seniorRefillEscrow`, per-user epoch cursors `lastClaimedEpoch`/
`lastMaterializedEpoch` bounding gas). Called by Cdp (bad-debt junior/senior absorb),
RevenueDistributor (`refillSeniorClaim` before crediting senior), Acquisition, and
the engine (`transmuterAssign`). Calls `CapController.updateOnSwap` on every swap.
Auth: owner/governance + `initialize(ltvDisco, capController)` one-shot back-wire.

### 1e. Oracle stack

**Oracle.sol** (~1,111 LOC, ~15 ext fns) — the collateral price oracle. **Drops the
Chainlink tier** relative to the Quint spec: UniV3 TWAP (primary, "fresh by
construction" — `observe([twapSecs, 0])`) + operator last-good fallback (secondary,
capped staleness) + per-asset circuit breaker. Median-of-routes sets are installed by
LtvDisco via `setRouteOracle` (`onlyLtvDisco`). Called by Cdp/SellWall for price + safety.

**CdtOracle.sol** (~195 LOC) — *not deployed in launch.* Manipulation-resistant CDT
price: medianizes the **top-5 Disco-vote-weighted CDT pools** (8h TWAP), clamps each
source to ±4% of the source median, then medianizes. Chainlink may **boost** the
median but never anchor it. One-way: never reads CreditPriceController.

**TwalOracle.sol** (~356 LOC) — per-asset circular buffer (48 slots × 30-min buckets,
dedup'd) computing a true time-weighted average liquidity, upgraded from the Quint
spec's arithmetic-mean simplification. No runtime invariant hook.

**CreditPriceController.sol** (~250 LOC) — *not deployed in launch.* RAI-style
redemption price + asymmetric minting bands. **Dormant until its own
`ACTIVATION_THRESHOLD = 30e16` (30%) latches**, read from `CapController.getStateView()`
baseline TWAP. Reads the CDT oracle; is never read back by it. This is the monetary
end-state engine — see §5.

**CapController.sol** (~297 LOC; `updateOnSwap` gated by an inline `msg.sender ==
transmuter` check reverting `NotTransmuter`, not a modifier) — a PD control
law on the CDT external-ratio TWAP that ratchets a **monotonically non-decreasing**
supply cap. Its own control law activates only after `MIN_PROTOCOL_AGE = 180 days`
AND `baselineTWAP ≥ MIN_EXTERNAL_THRESHOLD = 1e17` (10%). `updateOnSwap` is gated to
the Transmuter (`revert NotTransmuter`).

> **Precision note (corrects a common mis-statement):** it is *not* that "CapController's
> 30% gate activates CreditPriceController." CapController's own gate is **10% / 180-day**
> and it drives the supply cap. `CreditPriceController` has a **separate 30% gate**
> (`ACTIVATION_THRESHOLD = 30e16`) that it evaluates itself by *reading* CapController's
> baseline TWAP — its own comment: "Sits ON TOP of CapController's own 10%/180-day
> activation." (`CreditPriceController.sol` header + `_checkActivation`.)

### 1f. Revenue / rewards / vesting

**RevenueDistributor.sol** (~1,263 LOC, ~17 ext fns) — the revenue split. Default
launch split (`RevenueSplit`): disco 20% / junior 64% / senior 16% / reserve 0%.
Calls `Transmuter.refillSeniorClaim` before crediting senior (haircut-refill priority),
then credits junior/senior/disco/reserve. Also runs the **PORT-ONLY founder 1% skim
(STEP D-2.5)** to `FounderRevenue`. The legacy "lender pool" branch was deleted as dead
code. **Never references Staking** (see §6). Holds CDT `BURNER_ROLE` (burns reserve
against bad debt).

**Staking.sol** (~685 LOC, ~14 ext fns) — MBRN staking, per-MBRN-staked revenue index,
lock/perpetual-lock, unbonding queue. **NOT IN USE** (owner ruling 2026-07-06): no
production caller feeds `depositFee`, and `claimRewards` computes/emits but transfers
nothing. Live-if-deployed dead surface — see §6.

**Vesting.sol** (~837 LOC, ~22 ext fns) — three MBRN mint paths: legacy per-recipient
allocation, per-week transmutation schedule, and the **PORT-ONLY supply-proportional
founder vest** (9% over 4 years, basis `totalSupply − founderMinted`, frozen at
`finalizeFounderVest`). `claimFeesFor*` still calls the dead `Staking.claimRewards`
(pays nothing). Bounded by the `totalAllocationCap` passed at deploy.

**FounderRevenue.sol** (~96 LOC, ~5 ext fns) — PORT-ONLY minimal owned sweep-vault
receiving RevDist's 1% skim. Deliberately NOT `MembraneAccessControl`; 2-step ownership;
no invariants and no `nonReentrant` (single-trusted-caller design).

**PointsSystem.sol** (~603 LOC, ~18 ext fns) — flat per-user points ledger + multi-token
redemption; per-action allowlists (`setManagementSource`/`setAffiliateSource`/
`setManagerSource`/`setActionSource`) replace the Rust config-registry model. Fed by
Cdp/RevDist/Transmuter/Disco/Engine/Governance via those allowlists.

**SystemDiscounts.sol** (~164 LOC, 2 ext fns) — reduced to a single owner-governed
timed discount window; the prior MBRN-holding/staking discount curve was fully removed.
Read by Cdp for the borrow-rate discount.

### 1g. Governance / caps / acquisition

**Governance.sol** (~611 LOC, ~11 ext fns) — proposal lifecycle, quadratic voting
(`MembraneMath.isqrt`), expedited proposals, timelocked execution (the one low-level
`.call` in the system, CEI-ordered). **Interim Phase-C stand-in**: `castVote` takes
**caller-supplied** `voting_power` as a raw param; `stakingVotingPower` is set but
**never read**. NOT IN USE for live deployment as written — see §6.

**Acquisition.sol** (~796 LOC, ~19 ext fns) — adaptive MBRN emission window; can route
deposit MBRN through `LtvDisco.depositOnBehalf`. Rate-assurance is its only production
runtime invariant. Holds MBRN `MINTER_ROLE`. `initialize(disco, transmuter)` back-wire.

**LtvDisco.sol** (~3,221 LOC, ~59 ext fns — most external functions of any organ) —
depositor-funded MBRN discount-vault staking + oracle-route voting + revenue
distribution. Implements `queryAverageLTV` (consumed by `Collateral.currentMaxLTV`)
and `addExcessYield` (consumed by RevDist on empty-lender routing). Drives permissionless
onboarding (`_bootstrapAsset`) and the stake-weighted top-5 oracle route set
(`_recomputeActiveSet` → `Oracle.setRouteOracle`). The MBRN sink for bad-debt auctions.

### 1h. Vaults / periphery / lens / oracle adapters / libs

| Contract | Role / key facts | Auth gate |
|---|---|---|
| `vaults/DeploymentVaultBase.sol` (~983) | Abstract ERC4626: idle/venue/CDT-buffer payout, **non-transferable** shares, **delayed-UUPS** proxy via `UpgradeDelay` — the *only* sanctioned upgradeable surface (see §4). | Owner + announced upgrade timelock |
| `vaults/DeploymentVaultFactory.sol` (~210) | Permissionless proxy instantiation with a **funded conformance probe** (seed→deposit→withdraw-half→keep-rest-as-dead-shares) that doubles as inflation-attack hardening. | Permissionless (probe-gated) |
| `vaults/DeploymentVault{4626,AaveV3,YearnV2,USDe}.sol` | Venue adapters over the base. | via base |
| `periphery/CdpRouter.sol` | Stateless permit-or-allowance wrapper over Cdp using the PORT-ONLY `positionOperator` primitive; `_assertNoResidual` (never custodies funds). | none (delegated auth via CDP) |
| `lens/FrontendLens.sol` | Read-only aggregator over public views; no state. | view-only |
| `oracle/ChainlinkAdapter.sol` | Boost-only Chainlink reads. | — |
| `oracle/UniswapV3Adapter.sol` | UniV3 TWAP reads. | — |
| `oracle/DenomResolver.sol` | **Unwired** (no live importer). | — |
| `lib/AccessControl.sol` (`MembraneAccessControl`, ~271) | Two-role owner/governance, 2-step transfer, one-shot `initialize`, 14d+2d timelocked config changes (`_govOrTimelock`, `_applyConfigChange` with hard-cap validation). | base class |
| `lib/CdpInternal.sol` (~811) / `lib/CdpFixedRate.sol` (~561) | Position math, `insolvent`/`satSub` solvency, fixed-rate segment + aggregate caps. | libs |
| `lib/Math.sol`, `lib/Constants.sol`, `lib/V3PoolSelector.sol` (~635), `lib/Tokenfactory.sol`, `lib/UsdcCustody.sol`, `lib/UpgradeDelay.sol`, `lib/DeploymentDefaults.sol` | Primitives: guarded ratio math; system constants (incl. `FOUNDER_VEST_DURATION_S`); V3 route discovery/ranking; mint/burn token; per-clone custody; upgrade timelock; deploy defaults. | libs |
| `lib/DecimalNormalizer.sol` | **WIRED** — called at `Oracle.sol:973` (quote-liquidity floor) and `LtvDisco.sol:3213/3218` (`toCanonical`/`fromCanonical`); the `03-KNOWN-BY-DESIGN.md:69` "dead" note is now stale. The L9 unchecked-mul overflow has been **remediated in the working tree**: the `unchecked` block was removed and the scale-up multiply is now checked, reverting on overflow (`DecimalNormalizer.sol:20-24`). No live bug on the oracle path. (cf. membrane-config-and-flags §4) | Oracle, LtvDisco |
| `interfaces/IPhaseD.sol` / `IPhaseO.sol` | Canonical cross-organ call contracts. `IPhaseD` centralizes the bad-debt-cascade + Disco-auction signatures so parallel-built organs don't drift; `IPhaseO` covers the permissionless oracle-onboarding voting path. | — |

---

## 2. Cross-organ call / auth graph

Adapted from `audit/artifacts-2026-07/02-SYSTEM-MAP.md:61-75` and re-verified against
`DeployFullSystem.s.sol` `_wire()`/`_assertConformance()` (2026-07-08). Bracketed
`[Cn/Hn/Mn]` tags are audit finding IDs; see `evm-defi-audit` and the artifacts folder.

```
Cdp ──liquidate──> LiquidationEngine ──_step4──> LiqQueue ──> (bidders)
 │   (auth: msg.sender == positionView == Cdp — N12; keepers call Cdp.liquidate, never the engine)
 │                        │                        (auth: msg.sender == positionsContract == Engine)
 │                        ├─badDebt──> badDebtSink(=Cdp) / transmuterAssign(=Transmuter) / debtAuction(=0)  [M2]
 │                        └─sellCollateralViaWall──> UniswapV3SellWallRouter ──> Oracle
 │
 ├─_absorbBadDebt──> RevenueDistributor, LtvDisco, Transmuter(junior), Transmuter(senior)   [H5: try/catch now]
 ├─pullFee / sellCollateralViaWall  <──onlyEngine── LiquidationEngine                         [H6 open]
 ├─getPrice / isPriceSafe──> Oracle ──routes──> UniV3Adapter / ChainlinkAdapter(boost)        [M1/H14]
 ├─accrue / mintBorrow / burn <──onlyCdp── Debt  (sole CDT minter)                            [C5/H13]
 └─Collateral.currentMaxLTV ──> LtvDisco.queryAverageLTV

RevenueDistributor ──refillSeniorClaim──> Transmuter ; ──STEP D-2.5 (1%)──> FounderRevenue
                   ──sinks──> Transmuter(junior/senior) / LtvDisco(disco) / reserve   (NOT Staking)
LtvDisco ──_recomputeActiveSet──> Oracle.setRouteOracle (onlyLtvDisco)
         ──_bootstrapAsset──> Collateral.maybeOnboard (onlyDisco)
Transmuter ──updateOnSwap──> CapController (onlyTransmuter)   ← CreditPriceController reads CapController one-way
Acquisition ──depositOnBehalf──> LtvDisco ; Auction ──MBRN-sale──> LtvDisco (sends existing MBRN, no mint)
Vesting ──claimFeesFor*──> Staking.claimRewards                                       [C1: pays nothing — dead]
DeploymentVaultFactory ──clone+init──> DeploymentVault* ; ──sellToCdt──> SellWallRouter
```

**Auth model in one line:** every organ inherits `MembraneAccessControl` (two roles:
`owner` for admin/config, `governance` for capital-at-risk params, `owner != governance`
enforced by an invariant). Cross-organ calls are gated *single-trusted-caller* style: only `onlyCdp` (Debt,
Transmuter, RevDist, SellWallRouter, UsdcCustody) and `onlyEngine` (Cdp:733) are
real Solidity `modifier`s — `onlyDisco`/`onlyLtvDisco`/`onlyTransmuter` do NOT
exist as modifiers; they are inline `msg.sender` checks that revert `NotLtvDisco`
(Collateral.sol:174, Oracle.sol:838/873) or `NotTransmuter` (CapController.sol:110).
All are wired once in `_wire()` and asserted in `_assertConformance()`. After launch,
`renounceOwnership()` sets `owner = address(0)` and the wiring is permanent (§4).

**Constructor cycles are broken by post-deploy wiring, never by predicted addresses**
(one exception: Debt→CDP must be adjacent CREATEs; CDP's address is predicted). Examples
from `_wire`: RevDist defers its Transmuter sink to `address(0)` then `setTransmuter`
(SET-ONCE, flushes held revenue); Transmuter↔CapController (Transmuter first, then
`transmuter.initialize`); Auction↔Staking kept asymmetric.

---

## 3. Load-bearing design decisions (with WHY + canonical doc)

Each is intentional. **Do not "fix" these; they are in `03-KNOWN-BY-DESIGN.md`.**

| # | Decision | Why | Canonical source |
|---|---|---|---|
| D1 | **Bad-debt waterfall = `reserve→disco→junior→senior` cascade, no MBRN debt-auction.** | The Rust model required operator action + an MBRN auction. The port makes absorption automatic and mints no MBRN. | `specs/BAD_DEBT_WATERFALL.md` |
| D2 | **Revenue-stops + global largest-first recap** (in-flight rework). Before each *capital* step the cascade first burns that tranche's pending epoch revenue (8-step interleave: yield lost before principal). Residual becomes a per-`(asset,epoch)` senior "hole"; while any hole is open, **100% of every asset's revenue** (incl. the founder 1% skim) routes to the **largest open hole across all assets first** until `totalOutstandingHole == 0`. | Strict per-tranche seniority + system-wide solvency-first recap. | `specs/BAD_DEBT_WATERFALL.md` (PORT DIVERGENCE sections) |
| D3 | **Transmuter is a PSM: tranche capital IS the swap inventory.** Only `seniorRefillEscrow` is reserved from swaps; composition is steered by **deposit-gating** (`cdt_target_ratio` + alignment), never by reserving stake. | It's a peg-stability module, not a vault that hoards. The "swaps siphon tranche capital" framing is wrong *by design*. | `03-KNOWN-BY-DESIGN.md` §Transmuter; inline `Transmuter.sol:1425-1428` |
| D4 | **Frozen core / no proxy / no migration.** Core organs are write-once; after `initialize` + `renounceOwnership()` (`owner = address(0)`) cross-organ wiring is permanent and admin functions revert `NotOwner`. Innovation lives in third-party **extension contracts** on top of stable public interfaces (Bitcoin L1 vs L2 analogy). | Immutability as a credibility guarantee; self-pausing (`basketFrozenAutonomous`) instead of human pause. | `specs/AUTONOMOUS_COLLATERAL.md §9` (esp. §9.1) |
| D5 | **DeploymentVaults are the ONE sanctioned exception** to D4: delayed-UUPS via `UpgradeDelay`. | Yield venues need to adapt; the announced-upgrade timelock bounds the trust. | `DeploymentVaultBase.sol` + §11 |
| D6 | **Autonomous collateral onboarding.** 90-day no-withdraw window + Disco-driven starting LTV via permissionless `maybeOnboard`; no owner/governance step. Paired with stake-weighted top-5 oracle-route voting. | The protocol onboards assets without a governance bottleneck. (Real bugs *within* the model: stale-vote-after-unstake M6, spot-liquidity ranking H12 — not objections to the model.) | `specs/AUTONOMOUS_COLLATERAL.md §1-2, §7` |
| D7 | **Two-role owner/governance split + 14d+2d timelock + code-immutable hard caps.** Owner = admin; governance = capital-at-risk params; `owner != governance` (invariant). Category-A changes go `requestConfigChange → 14d + 2d → executeConfigChange`; `_applyConfigChange` validates every field against `MembraneConstants` hard caps that no config can exceed. | Time-bound, bounded governance that cannot exceed code-level ceilings. | `lib/AccessControl.sol` |
| D8 | **Founder economics are PORT-ONLY** (no Rust analogue): 9% supply-proportional vest (`Vesting.sol`) + 1% revenue skim (RevDist STEP D-2.5 → `FounderRevenue.sol`). | Port-specific launch economics. Parity audits must NOT flag as drift. | `03-KNOWN-BY-DESIGN.md §Founder` |
| D9 | **Position operators + owner-targeted payouts** (PORT-ONLY, owner-approved 2026-07-06): `Cdp.positionOperator` + `_authorizedFor` gate; mint/send/events retargeted `msg.sender`→`p.owner`. | Enables the stateless `CdpRouter` without the router custodying funds. Not parity drift. | `03-KNOWN-BY-DESIGN.md` → "Intentionally unwired / dead code" → "Position operators" bullet (register has no numbered items) |
| D10 | **Oracle drops the Chainlink tier.** UniV3 TWAP (fresh-by-construction) + operator fallback + circuit breaker only; Chainlink is boost-only in `CdtOracle`. `CdtOracle` medianizes the **top-5 Disco-vote-weighted** CDT pools with a ±4% inter-source clamp. | On-chain, manipulation-resistant, governance-minimal price. | `Oracle.sol` header; `CdtOracle.sol` header |
| D11 | **Synchronous reply-chain collapse.** The Rust 9-step SubMsg-reply liquidation becomes one synchronous `LiquidationEngine.liquidate` call (`_step1…_step9`); `Debt`'s intra-protocol callbacks are `onlyCdp` and deliberately NOT `nonReentrant` (a guard would deadlock the re-entrant cascade). | EVM has no SubMsg/reply; the port linearizes the chain and gates by trusted caller instead. | `Debt.sol:163-164` inline; LE `_step*` |

### The monetary end-state (D12) — CDT peg → floating sovereign currency

This is the project's defining ambition; **pegged operation is the bootstrap phase, not
the end state.** CDT launches pegged. The transition is **autonomous — no governance
trigger:**

1. `Transmuter.updateOnSwap` feeds `CapController` the CDT external ratio
   `(totalSupply − cdtInTransmuter) / totalSupply` on every swap.
2. `CapController` accrues a 180-day baseline TWAP. Its own control law stays dormant
   until `MIN_PROTOCOL_AGE = 180 days` AND `baselineTWAP ≥ 10%` (`MIN_EXTERNAL_THRESHOLD`),
   keeping `baselineTWAP` effectively suppressed before then.
3. `CreditPriceController` (its own `ACTIVATION_THRESHOLD = 30%`, derived from the IMF
   ~30% currency-substitution threshold) reads CapController's baseline TWAP via
   `getStateView()` and **latches `activated`** once it crosses 30% (permissionless
   `syncActivation`, also inside `poke()`).
4. Once active, the **asymmetric RAI-style bands** un-peg CDT: above ceiling → ceiling
   rises / redemption falls; below floor → redemption rises / floor frozen; dead zone
   within. The contract's own header states **"NO FIXED PEG / NO TARGET after
   activation."** This is **intent, not a defect** — do not flag it as a broken peg.

**Status (2026-07-08):** `CreditPriceController` and `CdtOracle` are **shipped but not
wired into `DeployFullSystem`** — the float is designed and unit-tested but not part of
the current launch deploy. For the SOTA framing / open problems here, see
`membrane-research-frontier`.

---

## 4. The invariant system

**`contracts/invariants/Invariants.sol`** is a single aggregator library. Its
`InvariantId` enum (`Invariants.sol:36`) is the **stable, append-only** catalog of
**163 organ-level predicates** (verified: `_SENTINEL_END` is the last entry; sum of the
per-organ blocks = 163 as of 2026-07-08). **New invariants MUST be appended; existing
IDs are never re-ordered** — off-chain tooling (Foundry traces, dashboards) indexes by
position. The aggregator returns `bool[] memory failures` indexed by `InvariantId`; the
caller picks the policy (revert / circuit-breaker / log), mapping deferred to
`specs/SOLIDITY_PORT_GUIDE.md`.

Per-organ predicate counts (from the enum section comments, re-verified):

| Organ | # | Organ | # | Organ | # |
|---|---:|---|---:|---|---:|
| Cdp | 14 | LiqQueue | 15 | Governance | 11 |
| Collateral | 7 | Transmuter | 27 | Staking | 9 |
| Debt | 7 | LtvDisco | 22 | Vesting | 6 |
| LiquidationEngine | 10 | Acquisition | 10 | RevenueDistributor | 8 |
| Auction | 9 | CapController | 8 | **Total** | **163** |

Called two ways: **(a)** at the tail of production state-changing functions as
defense-in-depth (runtime hook), and **(b)** from Foundry `invariant_*()` handlers as
the safety oracle. **Every capital-bearing organ carries a `*_no_unilateral_capital_loss_path`
invariant** (and, except CapController, a `*_owner_governance_distinct`) — this is the
enforcement anchor for the `CAPITAL_LOSS_SURFACE` discipline (see `membrane-change-control`).

**Organs WITHOUT a runtime `_checkInvariants`/`_assertRateAssurance` hook** (predicates
run only from the Foundry handler, not on-chain): Debt, LiqQueue, Vesting, Governance,
LiquidationEngine, Auction, SystemDiscounts, TwalOracle; FounderRevenue has no
invariants at all.

**Unported-Quint backlog convention.** Several per-organ invariant files hold
`// TODO: port from Quint inv_*` placeholders where the on-chain lift is deferred to
handler-side checks (e.g. history-witness or iteration-heavy predicates). As of
2026-07-08 there are **22** such `TODO: port from Quint` markers across
`CdpInvariants` (3), `LiqQueueInvariants` (5), `LtvDiscoInvariants` (5),
`TransmuterInvariants` (5), `CollateralInvariants` (2), `DebtInvariants` (1),
`LiquidationEngineInvariants` (1). Each names the exact Quint predicate it owes. When
you port one, remove the TODO and wire the real predicate; when you add a new invariant,
**append** to the enum.

---

## 5. What must hold — top conservation / solvency invariants (English + enforcement)

| Must hold | Enforcement point |
|---|---|
| A position may not mint debt unless solvent (LTV ≤ max) | `CDP_position_solvent_before_mint`, checked before mint in Cdp; solvency math in `lib/CdpInternal.insolvent` |
| No organ has a path that unilaterally destroys user capital | `*_no_unilateral_capital_loss_path` on every capital-bearing organ; the `CAPITAL_LOSS_SURFACE` row-before-handler rule gates new handlers |
| Total CDT debt stays under `debt_cap`; interest accrues by the formula; daily mint under quota | `DBT_debt_under_cap`, `DBT_accrued_interest_formula`, `DBT_minted_in_window_under_quota` in Debt; Debt is the **sole minter**, all mutators `onlyCdp` |
| Transmuter tranche balances sum to total; senior-refill escrow is always backed | `TR_tranche_sum_matches_total`, `TR_bad_debt_never_underflows`; the `invariant_escrow_is_backed` fuzz invariant (added for C6) |
| LiqQueue's tracked total equals the active bid sum; consumption is lowest-premium-first | `LQ_total_bid_amount_matches_active_sum`, `LQ_consumption_lowest_premium_first` |
| Revenue split ratios sum to one; no negative promises/reserve | `RD_split_sums_to_one`, `RD_promises_nonneg`, `RD_reserve_nonneg` |
| Supply cap is monotone and ≤ 1.0; cap is zero before activation | `CC_cap_monotone_ratchet`, `CC_cap_bounded_by_one`, `CC_cap_zero_before_activation` |
| `owner != governance` on every two-role organ | `*_owner_governance_distinct` |

---

## 6. Known-weak points (state them plainly)

| Area | Status as of 2026-07-08 | Detail |
|---|---|---|
| **Staking not in use** | Dead surface (owner ruling 2026-07-06) | `depositFee` has no production caller; RevDist never routes to Staking; `claimRewards` computes/emits but transfers nothing. Findings C1/H9/H10 **de-scoped**, not fixed. Live-if-deployed: re-deploying re-opens the gate. `docs/STAKING-REWARDS-PAYOUT-GAP.md`. |
| **Governance not in use as written** | Dead/interim (owner ruling) | `castVote` takes caller-supplied voting power; `stakingVotingPower` set but unread → complete bypass primitive (C7). **De-scoped**; do NOT deploy without wiring real stake reads. `Vesting.claimFeesFor*` calls the dead `Staking.claimRewards`. |
| **DenomResolver unwired** | Shipped, no live importer (grep confirms zero callers) | Latent bug (L12) matters only once wired. |
| **DecimalNormalizer WIRED** | Live at `Oracle.sol:973` + `LtvDisco.sol:3213/3218` | The `03-KNOWN-BY-DESIGN.md:69` "dead" note is stale. L9 (unchecked-mul overflow) is already **remediated in the working tree** — the mul was moved out of `unchecked` and now reverts on overflow (`DecimalNormalizer.sol:20-24`); no live bug (cf. membrane-config-and-flags §4). |
| **H6 open** | Analysis complete, not fixed | LiqQueue `liqPremium` dead code (confirmed vs Rust `bid.rs:607-608`); fixing needs a LiqQueue↔LE interface re-architecture (touches C3 sizing). Deliberately not rushed. |
| **H8 open** | Attempted, reverted | Transmuter post-wipeout share resurrection; conflicts with senior-refill epoch accounting; needs a per-generation share-supply redesign. |
| **LiqQueue "scale-rot"** | Accepted | Two `SCALE_FACTOR` bumps can zero an unclaimed bid (`LiqQueue.sol:966-991`); inherited from Liquity, annotated `OG_LIQUITY_REF`. Only flag if a change amplifies bump frequency. |
| **Untested interaction surfaces** | Coverage gaps | LE↔LiqQueue real interaction (C3 — LE tests mock the queue); bad-debt cascade fault isolation (H5 — no reverting-absorber test); multi-sink bad debt (M2 — no dual-sink test). |
| **`debtAuction` sink intentionally unwired** | By design | Present in LE but launch wiring sets it to `address(0)`. Wiring it *alongside* another sink = double-booking (M2). The unused hook itself is by design. |
| **CreditPriceController / CdtOracle not in launch deploy** | Shipped, not wired | The peg→float monetary end-state (§5) is designed + unit-tested but not part of `DeployFullSystem`. |
| **EIP-170 size violations** | Launch blocker | `forge build --sizes` FAILS: **Cdp 49,802 B** (2026-07-08), **LtvDisco 48,144 B** (2026-07-11 refresh; was 47,068), **Transmuter 37,910 B** (2026-07-08) runtime, all > the 24,576 B limit. Canonical byte table + reduction targets: `membrane-launch-campaign` §1.2 (source of truth; these figures rot as the WIP lands). |
| **drift.yml checks a stale core branch** | Known CI gap — flag, don't route around | `.github/workflows/drift.yml` checks out `membrane-core` at `fetch-depth: 1` with no `ref:`, so it uses that repo's **default branch** (stale) rather than the canonical parity tip. Flag it; do not silently work around the drift gate. |

**Source-of-truth reminder.** Rust parity is against the sibling repo
`/Users/EBmic/membrane-core` (branch `new-age-cdp`), **except where the Quint spec
(`specs/quint/`, `specs/SPEC_MAP.md`) deliberately amends behavior — there the SPEC
wins.** Do not treat membrane-core's uncommitted working tree as canonical. See
`membrane-port-semantics`.

---

## Provenance and maintenance

This skill was verified against the working tree at HEAD `04ba404` (dirty) on
**2026-07-08**. Re-verify each volatile group before relying on it:

```bash
# Repo root for all commands:
cd /Users/EBmic/membrane-solidity

# (a) The 20 deploy organs + wiring graph (authoritative):
sed -n '/console2.log/p' script/DeployFullSystem.s.sol        # organ list
grep -n 'initialize\|setTransmuter\|grantRole\|_assertConformance' script/DeployFullSystem.s.sol

# (b) CreditPriceController / CdtOracle NOT in launch deploy:
grep -rn 'new CreditPriceController\|new CdtOracle' script/    # expect: none (tests only)

# (c) Monetary end-state thresholds:
grep -n 'ACTIVATION_THRESHOLD' contracts/CreditPriceController.sol   # expect 30e16
grep -n 'MIN_EXTERNAL_THRESHOLD\|MIN_PROTOCOL_AGE' contracts/CapController.sol  # 1e17 / 180 days
grep -n 'updateOnSwap\|NotTransmuter' contracts/CapController.sol    # onlyTransmuter gate

# (d) Invariant catalog size (append-only) + per-organ counts + backlog:
awk '/enum InvariantId/,/_SENTINEL_END/' contracts/invariants/Invariants.sol | grep -c ','
grep -rc 'TODO: port from Quint' contracts/invariants/*.sol | grep -v ':0'   # 22 total on 2026-07-08

# (e) Auth gates (single-trusted-caller model):
grep -n 'onlyCdp' contracts/Debt.sol
grep -n 'onlyDisco\|addAssetAtInstantiate\|maybeOnboard' contracts/Collateral.sol
grep -n 'positionsContract' contracts/LiqQueue.sol            # liquidate gated to Engine

# (f) EIP-170 sizes (launch blocker — expect FAILURE on Cdp/LtvDisco/Transmuter):
forge build --sizes 2>&1 | grep -E 'Cdp |LtvDisco |Transmuter |exceeds'

# (g) Frozen-core + drift-gate facts:
sed -n '405,426p' specs/AUTONOMOUS_COLLATERAL.md               # §9.1 renounceOwnership => owner=0
sed -n '20,35p' .github/workflows/drift.yml                    # stale-branch checkout
```

When the deploy script, the `InvariantId` enum, or the size output disagrees with a
claim above, **the repo wins** — update this skill and note the date.
