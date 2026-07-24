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

- **`RedemptionEngine` has no Rust counterpart; it can `slash` vaults, and it asks every exposed vault for
  its full AUM-pro-rata share regardless of the vault's reported liquidity.** → PORT-ONLY fast-lane lender
  liquidity (HP-3/6/8/25/38c). It walks the registry buckets ASCENDING (lowest realized-payment first),
  pro-rata by AUM within each 0.5% bucket, bounded (MAX_WALK=32). **G9 (required ruleset):** redemption
  always settles in USDC; the engine walks EVERY redemption-exposed (non-CDT) vault (`registry.redemptionExposed`)
  and asks each for its AUM-pro-rata share capped by its own AUM — NOT by self-reported liquidity, so a
  vault cannot dodge by reporting zero. A vault that can't source/swap USDC for its share is SLASHED the
  shortfall (or the full allocation on revert — the engine try/catches so one vault can't DoS the walk).
  **G2:** `serveRedemption` pulls ONLY the CDT it actually serves (1:1 at peg), so an under-serving vault
  leaks nothing; the engine decrements `remaining` by `got`, and the unserved remainder backs a claim
  exactly. **G1:** auth is `registry.redemptionEngine()` (single source of truth) — every listed vault is
  redemption-wired by construction, cannot opt out. **G5:** claims are strict-FIFO seniority (`fulfillClaim`
  only fills `nextSeniorClaim`); **G3:** `cancelClaim` lets a lender reclaim locked CDT. Do NOT flag the
  slash-on-under-serve, the AUM-not-liquidity sizing, the walk over non-USDC vaults, or the FIFO seniority
  as bugs. → Source: HP-3/6/8/25/38c; §A9; gaps G1/G2/G3/G5/G9.

- **`CuratorRegistry.avoidanceRate()` is wired and returns STORED state that never reverts; it holds-last
  when the discovery set is empty; and a sub-3% vault is ignored.** → It implements `IAvoidanceRateSource`
  (HP-35/35b): the AUM-weighted `realizedRate` of the redemption-EXPOSED members of the LOWEST bucket that
  has a QUALIFYING member, where **G4** requires a member to hold ≥ `MIN_AUM_DISCOVERY_BPS` (3%) of total
  exposed AUM — a dust-only bucket is passed over to the next meaningful one, so a dust vault can neither set
  nor drag the borrower rate (gaming it costs ≥3% of exposed TVL in bonded capital). Seeded to a 1% genesis
  constant (§A11); refreshed on bucket mutations via an O(1) `_minNonEmptyBucket` hint. A stored read is
  deliberately non-reverting so Cdp's hard-revert-on-wired-broken seam is safe; CDT-denominated vaults are
  excluded via `redemptionExposed[]` (an `asset()==cdt` probe at `list()`). Do NOT flag the non-reverting
  view, the CDT-vault exclusion, or the 3% floor. → Source: HP-35/35b; §A11; gap G4.

- **Every curator asset-holding contract asserts `heldBalance >= trackedLedger` on its money paths and
  reverts on a mismatch.** → Owner requirement (exploit tripwire): `RedemptionEngine._assertSolvent`
  (cdt.balanceOf ≥ `claimedCdt`), `CuratorVault._checkHeldLedgers` (cdt ≥ `cdtBufferLedger`, asset ≥
  `idleLedger`), `CuratorRegistry` `inv_bond_conservation` (cdt ≥ `totalBonded`). `>=` (not `==`) tolerates
  donations and venue-deployed capital. A drain that bypasses the ledger trips these immediately. Do NOT
  flag the strict guards as over-restrictive. → Source: owner requirement (state-vs-balance).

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
  intentionally settable-but-zero. **G10:** the value-moving liquidation paths (liquidateNative/Profile,
  liquidationEvent) are gated `onlyLiquidator` (owner-set; the W6 consumer; zero disables liquidation);
  registration + deposits stay permissionless. Its never-overstate safety is proven by the 10 Foundry
  invariants mirroring the Quint model. Do NOT flag the zero pot seam / zero liquidator as an incomplete
  wire (W6 wires both). → Source: HP-50/51/52/52b/53/54; §A9/§A11; gap G10; `docs/HP54-GAS-REPORT.md`.

## Curator layer — W5 (PORT-ONLY; added 2026-07-22)

Deposit-pro-rata supply-cap voting — **no Rust / CosmWasm analogue** (honey-pot redesign,
`docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md` §A7 HP-41). Parity audits MUST NOT flag as drift.

- **`DiscoCapVoting` is a SEPARATE contract that READS LtvDisco (deposit weights + lock state) and WRITES
  a computed supply cap into the CDP through a new `Cdp.setVotedSupplyCap` seam; LtvDisco's bytecode is
  unchanged.** → PORT-ONLY HP-41. It is separate BY DESIGN, not an oversight: LtvDisco is EIP-170-red and
  has NO on-chain per-entity proposal storage or depositor enumeration (the Rust per-slot vote vector lives
  off-chain, port plan decision #4, `LtvDisco.sol:234-235`), so the proposal ledger + append-only voter set
  live in `DiscoCapVoting`. The applied cap is the deposit-weighted average of live proposals (Σ w·cap / Σ w,
  mirroring `LtvDisco.queryAverageLTV` and `CuratorRegistry.avoidanceRate`). Do NOT flag the extra contract,
  the CDP seam, or the off-chain-fed voter set as missing-Rust or an incomplete wire. → Source: HP-41; §A7.

- **A fresh or exiting deposit confers ZERO cap-vote weight; the applied cap can move only a bounded fraction
  per epoch; and a voted value above `MembraneConstants.MAX_SUPPLY_CAP` is silently capped, never applied
  verbatim.** → The four HP-41 guardrails: (a) `committedWeight` counts only deposits aged ≥
  `COMMITMENT_PERIOD_S` (14d) and subtracts pending-unstake VT — a whale cannot deposit→vote→exit; (b)
  `applyCap` clamps the move to `MAX_CAP_CHANGE_PER_EPOCH_WAD` (20%) off the LIVE CDP cap, ≤ once per
  `EPOCH_S` (7d); (c) the code-immutable `MAX_SUPPLY_CAP` ceiling is never votable — clamped in
  `DiscoCapVoting` AND re-enforced in `Cdp.setVotedSupplyCap` (defense in depth); (d) the HP-40 skin metric
  (`FrontendLens.managerSkin`) is emitted in `CapVoted` and returned by `voteOf`, so a cap vote is never read
  without the proposer's skin. `Cdp.setSupplyCapVoter` is SET-ONCE and the seam reverts `NotSupplyCapVoter`
  while unwired. Do NOT flag the zero-weight-fresh-deposit, the clamp-to-ceiling, or the per-epoch cap on
  cap moves as bugs — they are the mitigation. → Source: HP-41 (a)-(d); §A7; `specs/CAPITAL_LOSS_SURFACE.md`
  HP-A11.

## Curator layer — W6 Stage 3 (PORT-ONLY; added 2026-07-22)

The transmuter-as-liquidator cascade backstop — **no Rust / CosmWasm analogue**
(honey-pot redesign, `docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md` §A9 HP-45/46/47/49/51,
`docs/W6-TRANSMUTER-LIQUIDATOR-DESIGN.md`). Parity audits MUST NOT flag as drift.
PORT-ONLY N4 — the `.qnt` specs are intentionally NOT extended for it.

- **`LiquidationEngine` gained a NEW cascade step `_step4b_lqProfileBackstop`, inserted INTO the frozen
  9-step liquidation core BETWEEN `_step4_lqQueue` and `_step5_sellWall`, and it calls OUT to the
  Transmuter (`drawForLiquidation`) + `LqProfileRegistry` (`liquidationEvent`).** → This is the W6
  Stage-3 frozen-core insertion (owner-approved engine change, HP-45 "one more liquidity-source step
  behind an interface"; it overrides HP-49's early "no engine changes" simplification, which the owner
  acknowledged is mutually exclusive with HP-51's "CDT stays in the pot"). LiqQueue premium bids run
  FIRST (competition → cheaper premiums), the transmuter tranche-CDT backstop SECOND (fixed/bounded
  premium), sell-wall + bad-debt LAST. The step is a NO-OP whenever `lqRegistry`/`lqTransmuter` are
  unwired (`address(0)`) or there is no credit price, so every pre-W6 unit graph is behaviour-identical
  — do NOT flag the added step as a cascade-ordering regression, nor the new engine→Transmuter /
  engine→registry calls as unexpected cross-organ coupling. → Source: HP-45; `docs/W6-...-DESIGN.md`.

- **The backstop draws tranche CDT from the Transmuter pot, BURNS it to repay debt, and the drawn CDT
  is "off-book" (it never touches the tranche `total_staked`/`vault_token_supply` ledger).** → Intended
  HP-51 double-dip: the CDT stays in the pot backing swaps/exits until a fill, then `drawForLiquidation`
  moves exactly the registry-`consumed` amount to the engine (rate-assurance-gated Transmuter-side, but
  vacuously — the ledger is not mutated, so the share rate stays FLAT on the draw). The engine burns
  that CDT because it repaid debt at parity (CDT supply must track the debt decrement; parity with how
  the LiqQueue burns bidder CDT and the sell-wall router burns swap proceeds). The engine holds the CDT
  `BURNER_ROLE` for exactly this. Do NOT flag the off-book draw as an untracked leak, nor the engine
  burning CDT as a new mint/burn authority surprise — it is the repayment. → Source: HP-49/51;
  `Transmuter.drawForLiquidation` docstring.

- **The registry can return a `consumed` STRICTLY BELOW the amount asked (e.g. 49 for a 50 ask), and the
  premium schedule lives in the ENGINE as a code constant, not in the registry.** → Both are by design.
  (1) `LqProfileRegistry.liquidationEvent` floors the per-profile pro-rata and clamps to `usablePot ×
  80%` — understatement is the safe direction (never-overstate invariant); the engine treats `consumed`
  as authoritative and never assumes more. (2) The `LqProfileRegistry` is premium-AGNOSTIC (`tier` is an
  opaque `(asset,tier)` slot key); the tier→premium mapping is `LiquidationEngine._tierPremiumWad` — a
  code-immutable, non-discretionary schedule (tier 1 = 1%, 2 = 5%, 3 = 10%), each ≤
  `LQ_BACKSTOP_MAX_PREMIUM_WAD` (50%), consumed ascending (cheapest first). This satisfies HP-47
  "premium fixed/bounded, not discretionary" — there is no owner lever and no per-liquidation premium
  input. Do NOT flag the under-ask fill as a shortfall bug, nor the engine-side premium constant as a
  "missing registry premium" — the registry deliberately does not carry one. → Source: HP-47/50/51;
  `LqProfileRegistry` never-overstate invariants; `_tierPremiumWad`.

- **The won collateral is NOT auctioned synchronously by the engine; it is delivered to the Auction sink
  and the tranche is recorded as the proceeds beneficiary via event, with proceeds returning through the
  existing RevenueDistributor→`addRevenue` path (epoch-deferred).** → HP-46 Option B, resolved F3. A
  synchronous handoff is too invasive AND partly unfinished: the engine is NOT an authorized
  `startAuction` caller (auth = owner|positionsContract|stakingContract), the proceeds round-trip is
  multi-tx/market-driven, and the `RevenueDistributor`→Transmuter `creditJuniorRevenue`/`creditSeniorRevenue`
  credit hooks are stubbed (Phase-D unfinished — a PRE-EXISTING gap, not W6's). So `_step4b` seizes the
  won collateral out of the position (decrementing `collateralAmounts`, floored + capped at the
  collateral that remains — NEVER oracle-valued at exit, priced at the same liquidation
  creditPrice/cAssetPrices the rest of the cascade uses), delivers it to the `lqAuction` sink, and emits
  `LqBackstopRecycled(...)` recording the junior/senior beneficiary split; the owner/keeper lists it in
  the Auction's trusted-top-up mode and proceeds credit the tranche via the existing revenue path,
  epoch-deferred. A same-block direct-to-tranche path is the documented v2 option. Do NOT flag the
  deferred/keeper-mediated recycle or the beneficiary-by-event as an incomplete wire — it is the F3
  design of record. → Source: HP-46B; `docs/W6-...-DESIGN.md` F3.

## Curator layer — W7 (PORT-ONLY; added 2026-07-23)

Automated rule-based curator templates — **no Rust / CosmWasm analogue**
(honey-pot redesign, `docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md` §A12 HP-55..59).
Parity audits MUST NOT flag as drift. PORT-ONLY N4 — the `.qnt` specs are
intentionally NOT extended for it. The whole point is these templates RIDE the
existing (W2/W3/W6) machinery: they are NEW contracts only
(`contracts/vaults/rulevaults/`), and the frozen core — `CuratorVault`,
`Transmuter`, `LqProfileRegistry`, `LiquidationEngine`, `CuratorRegistry` — is
UNCHANGED. The §A12 open question (rule-parameter immutability vs narrow-band
tunability) is RESOLVED to **immutability** for trustless zero-discretion: every
rule parameter is `immutable`/constructor-fixed and there is no owner, guardian,
or setter on either template — the only mutating entrypoints are the standard
4626 deposit/withdraw plus PERMISSIONLESS cranks.

- **`RotationStrategist` (Template 1, HP-58(1)) is set as the ALLOCATOR of an
  otherwise-standard `CuratorVault`, and drives venue rotation purely through
  the vault's EXISTING `reallocate`/`setSupplyQueue` allocator surface — the
  `CuratorVault` bytecode is NOT changed.** → This is the HP-56 role collapse:
  curator → immutable rule; allocator → the strategist as a permissionless
  `rotate()` crank; owner → renounced onto the strategist (which has no admin
  code path); guardian → unnecessary. `rotate()` samples each venue's ERC-4626
  share rate (`convertToAssets(1e18)`), ranks venues by TRAILING REALIZED yield
  since the last snapshot, and shifts `maxShiftBps` of deployed capital from the
  worst to the best venue via `reallocate` — always sized down to the source
  venue's position AND instant liquidity AND the destination's cap headroom, so
  the vault's net-zero reallocation invariant (`withdrawn == supplied`) always
  holds. Cadence-guarded (spam-proof), deterministic (immutable venue-set order
  breaks ties), reverts `NoProfitableShift` as a pure no-op when no improving
  move exists. Do NOT flag the strategist-as-allocator, the permissionless
  crank, or the "no owner" shape as a missing access control — the absence IS
  the design (zero discretion). → Source: HP-55/56/57/58(1); `§A12`.

- **`LqBidderVault` (Template 2, HP-58(2)/HP-59) is a NEW ERC-4626 vault
  (asset = CDT) that IS the depositing tranche user (HP-49) and values its NAV
  as `userTranches shares × total_staked / vault_token_supply` — the live
  tranche share rate — NOT by handling raw collateral.** → Intended F2 aggregate
  model. `totalAssets() = idle CDT + (shares × share rate)`, which is EXACTLY how
  `Transmuter.exitVault` prices a stake on withdrawal (`vt × total_staked /
  vault_token_supply`), so NAV == realizable value at peg. When the W6 backstop
  wins collateral, the Transmuter converts it and `addRevenue`s CDT into the
  tranche, RAISING `total_staked` and thus the share rate — so the wrapper's NAV
  appreciation from liquidation premiums is AUTOMATIC and there is no bespoke
  NAV-valuation window (prompt realization is the Transmuter's job). The vault
  deposits pooled CDT via `enterVault` and elects premium tiers BY RULE via
  `toggleLqBid` on a permissionless `elect()` crank (a fixed immutable tier
  ladder, `Σ elected ≤ shares`), stakes the **SENIOR** side (junior=false) so
  exits need no switching-intent machinery, and withdraws pro-rata via
  `exitVault(WithdrawAs.CDT)` after deflating its LQ election. Do NOT flag the
  share-rate valuation as an unbacked NAV, nor the wrapper never touching raw
  collateral as a missing settlement leg — the tranche share rate IS the
  settlement. → Source: HP-49/58(2)/59; `LqBidderVault.tranchePosition`; `§A12`.

- **The `LqBidderVault` is listed as a curator vault and pays the protocol % on
  realized gains (`registry.list` + `settleProtocolPayment` →
  RevenueDistributor + `recordPayment`/`setAum`), even though it is NOT a
  `CuratorVault` — enabled by making the registry's single trusted factory the
  `RuleVaultFactory` SUPERSET.** → This is the ONE seam that touched the deploy
  wiring (never the frozen core). `CuratorRegistry.list` gates on
  `isFactoryVault(vault)` and the registry trusts exactly one factory
  (conformance-pinned `vaultFactory() == curatorFactory`). `RuleVaultFactory`
  IS-A `CuratorVaultFactory`: it mints BYTE-IDENTICAL `CuratorVault`s for every
  existing path (zero behavior change; the conformance equality is preserved)
  AND recognizes `LqBidderVault`s in the same `isFactoryVault` set. The
  `LqBidderVault` init code is held in a split `LqBidderDeployer` so the factory
  stays under EIP-170. Listing a CDT-denominated wrapper is SAFE: the
  `RedemptionEngine` skips non-redemption-exposed (`asset()==cdt`) vaults
  (`RedemptionEngine.sol:254`), so `serveRedemption`/`slash` are never invoked
  on it — it sits in the ranking buckets only. The `settleProtocolPayment`/
  `setAum`/`declareRate` cranks are guarded by `isListed`, so an unlisted
  deployment still auto-compounds; it just does not rank. Do NOT flag the
  factory superset or the CDT-vault listing as an unexpected trust surface — it
  is the minimal ride that avoids editing the frozen `CuratorRegistry`. →
  Source: HP-56/57/59; `RuleVaultFactory` NatSpec; `§A12`.

- **Both flagship rule vaults are deployed in a dedicated `_wireRuleVaults`
  frame (HP-59 bootstrap) that lives OUTSIDE the existing curator/HP-41/backstop
  wiring frames; the RotationStrategist flagship's venue caps are SUBMITTED at
  deploy but accepted post-launch by a keeper (the `CuratorVault` cap-RAISE
  timelock cannot elapse inside a single deploy block).** → By design. The
  deploy wires the strategist as allocator, submits the caps, lists the vault,
  and RENOUNCES the human owner onto the strategist (`CuratorVault` blocks
  `transferOwnership(address(0))`, so ownership collapses onto the rule contract
  which has no admin code path). The permissionless `acceptCap` +
  `RotationStrategist.syncSupplyQueue` cranks complete venue onboarding once the
  1-day timelock elapses. Do NOT flag the pending caps / un-set supply queue in
  a fresh deploy sim as an incomplete wire — the timelock is the frozen
  `CuratorVault`'s, and completing it is the documented keeper step. → Source:
  HP-59; `script/DeployFullSystem.s.sol` `_wireRuleVaults`; `§A12`.
