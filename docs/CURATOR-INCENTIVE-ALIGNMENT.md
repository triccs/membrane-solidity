# Curator Incentive Alignment — L1/L2/L3 + fee-first-loss, every curator-like role

Owner rulings 2026-08-23: the curator principal-agent problem is unsolved
(confirmed by research — see §1); build the three points levers plus the
Gearbox-style fee-first-loss leg; drawdown discounts must key to REALIZED
PRINCIPAL LOSS only, never price fluctuation; apply to every curator-like
role — curator vaults first, then deployment-vault venue operators, then
Transmuter tranche managers. L6 (stability multiplier) rejected; L4
(risk-priced weight) at most a crude venue cap.

## 1. Problem and evidence (condensed)

Curator payoff today is convex: fee share of realized gains only, points
weight ON that fee (amplifier), downside bounded by a bond that slashes
only on payment+redemption failure — allocation risk is unpriced.
Evidence base: Stream Finance Nov-2025 (~$285M contagion; curators
earning gains-only fees, zero clawback anywhere, depositors bore all
principal loss); curator take-rates correlate with strategy beta (arXiv
2512.11976); Gauntlet-vs-Steakhouse same-market A/B — one flow-cap config
separated $5.95M loss from $0; Yearn iterated strategist comp for five
years and ended at code-constrained strategies. TradFi: co-investment is
the strongest measured lever; deferral works only when enforcement is
automatic; every slashing design in DeFi prices failures ex-post, never
risk ex-ante.

## 2. The four mechanisms

### L1 — skin multiplier (with floor-to-earn)
RiskManager-class weight becomes `feeValue × f(skinRatio)`:
- `skinRatio` = curator's own capital in the thing they manage ÷ managed
  TVL, TIME-WEIGHTED over the epoch (defeats deposit-before-snapshot wash
  skin), measured through loss-adjusted balances (principal-true).
- `f`: 0 below a minimum skin floor (no skin ⇒ NO RiskManager weight at
  all), rising concavely to a cap (buying skin must not be profitable
  purely for the multiplier).
- PROPOSED parameters (owner to rule): floor 1% of managed TVL;
  f = 1 + sqrt(min(skinRatio, 10%) / 10%) — i.e. 1x at the floor rising
  to 2x at ≥10% skin.

### L2 — epoch vesting + loss-linked forfeiture
RiskManager-class claims stop being claimable at epoch close; they vest:
- `claim(epoch, RiskManager)` requires `currentEpoch ≥ epoch + K` AND no
  forfeiture event for the curator in `[epoch, epoch+K]`.
- Forfeiture events: (a) a CuratorRegistry slash of any vault the curator
  operates; (b) a REALIZED loss materialized at settlement (see L3's
  signal). Forfeited weight is simply never claimable (unminted, like
  rounding dust — no redistribution machinery).
- Structural note: forfeiture is keyed to the CURATOR ADDRESS, zeroing
  their unvested RiskManager weight for the affected epochs — coarse
  (one bad vault forfeits the operator's whole class accrual) but avoids
  4-deep (epoch, class, user, vault) attribution state. The coarseness is
  a feature: it prices operating a bad vault against everything else the
  curator does.
- Sacrificed-fee points (the 2x toggle) in RiskManager class route
  through the SAME vesting — this is what turns the sacrifice toggle from
  a price into a survival signal (research L5 finding).
- PROPOSED: K = 3 epochs (90 days).

### L3 — realized-drawdown discount (floored)
Weight accrual is discounted by realized principal loss in the epoch:
`weight = feeValue × f(skin) × (1 − g(loss))` where
- `loss` = REALIZED principal loss ÷ managed TVL for the epoch, from the
  loss signals in §3 only — settlement deltas and slash events. Oracle
  marks, collateral price moves, and unrealized venue drawdowns NEVER
  count (owner requirement; symmetric with HP-34's realized-gains-only).
- `g` linear, CAPPED: discount never exceeds 75% (floor 0.25x). The floor
  is the anti-HWM-pathology guard: a curator must always retain marginal
  upside for prudence, or a deeply-discounted curator rationally
  maximizes variance (measured in TradFi: funds 20% underwater raise
  volatility ~192bps). The real deterrent for large losses is L2's
  forfeiture, which scales with everything already earned.
- WINDOWED AND RECOVERABLE (owner requirement 2026-08-23 — a permanent
  discount is the underwater trap in slow motion). Implemented as a
  per-curator decaying loss score rather than a raw per-epoch ratio:
    on realized loss:   lossScore += loss ÷ managedTVL
    on realized gain:   lossScore −= gain ÷ managedTVL   (earn-back,
                        floored at 0 — recovery through performance)
    at each epoch close: lossScore ×= DECAY               (the window —
                        a clean curator's discount fades automatically)
    discount = min(75%, SLOPE × lossScore)
  So a discount is escaped two ways: deliver realized gains (fast) or
  run clean epochs (automatic). Precedent for the trailing shape:
  CuratorRegistry's 30-day trailing-payments ring.

### G — fee-first-loss buffer (Gearbox pattern)
The curator's FEE stream itself becomes the first loss tranche:
- At settle, the curator leg does not pay out immediately; it accrues to
  a per-vault `feeBuffer` held for K epochs (same K as L2).
- Realized losses draw the buffer FIRST — before depositor principal is
  touched — routed to the vault's assets (backs share price).
- Buffer amounts older than K epochs release to the curator (and their
  affiliate leg) on the next settle.
- This changes the curator's payoff at the MONEY layer the way L2 does at
  the points layer; together they create the negative leg incentives
  cannot fake. Interaction with the existing implicit HWM (fees already
  stop while underwater): kept — the buffer covers losses, the HWM gates
  new fee accrual until recovery.

## 3. Role × surface matrix (verified 2026-08-23)

| Role | Fee | Skin signal | Realized-loss signal | Points today |
|---|---|---|---|---|
| VenueVault curator | curatorFeeWad on realized gain (settle) | NONE (gap — add curatorSkin: time-weighted balanceOf(curator) of vault shares, lens + on-chain accumulator) | implicit HWM (gain==0 early-return; lastSettledAssets never lowered) + registry slash (vault-keyed bond, payer not necessarily curator) | RiskManager (fee value) |
| DiscoVault curator (P2; was "LtvDisco manager" — the per-user manager was DELETED in Stage 1 and this population now lives in the pooled `DiscoVault` template, S5) | `curatorFeeWad` on claimed CDT revenue (`processRevenue`; the historic "managerFee bps on claimed revenue", CDT-denominated by construction) | base L1 accumulator: (registry bond + time-weighted own shares) ÷ managed MBRN TVL | `depositLossIndex` haircuts on the vault's pooled book — genuine principal loss → `settleLoss` → base loss bridge (forfeiture + pro-rata bond slash) | RiskManager (fee value); Lender-class accrues to the VAULT and passes through to end depositors (`claimLenderPoints`/`collect`) |
| DeploymentVault operator | NONE (keeper fee only, to arbitrary keepers) | none | none | none |
| Transmuter native manager | transmuterManagerFee DECLARED BUT DEAD (never charged — dormant flow) | none | none (generic waterfall only) | none |
| Rule vaults (LqBidder etc.) | via CuratorRegistry listing | = VenueVault population | = VenueVault population | = VenueVault population |

Checked and NOT curator-like: RevenueDistributor sinks (set-once wiring,
no discretion), LtvDisco route/cap voting (self-stake-weighted only).

## 4. Per-population application

**P1 — VenueVault curators (build first, full stack).**
New: `curatorSkin` accumulator (time-weighted own-share balance; same
vesting window applied to the skin measurement so wash-skin buys
nothing). OWNER RULING 2026-08-26: the registry bond COUNTS toward skin —
`skin = (bondOf(vault) + curatorShareValue) / managedTVL` — bond and
own-shares are interchangeable uses of capital (curators are likelier to
bond than to deposit into their own vault). Interchangeability condition
(S3, load-bearing): `reportCuratorLoss(lossRatio)` must also slash the
registry bond pro-rata, so bonded capital bleeds on allocation losses
exactly as share capital does; without that bridge the bond is only
misconduct-exposed, not allocation-exposed, and the sum would overstate
skin. "No bond, no points" falls out of the floor: bond==0 and shares==0
→ skin below `OWNER_TBD_SKIN_FLOOR_WAD` → zero RiskManager weight. Loss
events emitted at settle when `totalAssets <
lastSettledAssets` materializes a realized delta AND on registry slash;
`feeBuffer` (G) in the vault; PointsSystem RiskManager vesting (L2) and
the multiplier/discount applied at award time (L1/L3 factors computed by
the vault, passed with the award — the vault is the audited template, the
same trust root as the award itself).

**P2 — LtvDisco managers → DiscoVault curators (DONE, S5 2026-08-27).**
The population now lives in the pooled `DiscoVault` template
(`contracts/vaults/DiscoVault.sol`, `is AlignedVaultBase`): the base L1
accumulator replaces the managerSkin lens; `depositLossIndex` shortfalls
surface through `settleLoss` into the base loss bridge (L2 forfeiture +
L3 score + `slashOnLoss` pro-rata bond slash); G applies to the
curator-fee leg at claim time as a CDT-denominated FIFO buffer with the
same `VESTING_EPOCHS` clock. CHOSEN (flagged): the CDT buffer VESTS ONLY
— it does not first-loss absorb, because vault losses are
MBRN-denominated and no CDT→MBRN conversion venue exists (the base's
MBRN buffer stays empty by construction, so its first-loss draw is 0).

**P3 — DeploymentVault operators — FORK for owner ruling.**
Full-stack gap: no fee, no skin, no loss signal, no points. Their
discretion is liveness-shaped (divest/reinvest/pause moves funds between
venue and vault custody, not out), and HP-2 deliberately made wrappers
feeless ("Blue layer — creators build to use"; economic machinery
attaches to the curator layer above). Options:
  (a) EXCLUDE — keep wrappers feeless per HP-2; alignment is structural
      (audited templates + the curator layer above carries L1-3).
      RECOMMENDED: adding a fee here contradicts a settled ruling and
      creates a stack with nothing to defer.
  (b) INCLUDE — new operator fee + full L1-3+G stack; reverses HP-2's
      feeless-wrapper decision; only justified if wrapper operators are
      expected to exercise real allocation discretion later.

**P4 — Transmuter native managers — FORK for owner ruling.**
The declared-but-never-charged `transmuterManagerFee` violates the
no-dormant-flows ruling on its own. Options:
  (a) DELETE the dead fee field + setters (the rule-vault layer is the
      real tranche-manager population and is already covered via P1).
      RECOMMENDED unless native human tranche-managers are a product
      goal.
  (b) WIRE it — charge the fee on managed users' realized appreciation at
      their touches (the tithe-ledger machinery shows the shape), then
      apply the full stack. Real build; only worth it if the native
      manager role is meant to carry AUM.

## 5. Parameters requiring owner numbers

**STATUS 2026-08-27: S2 (PointsSystem alignment layer, L1+L2+L3) is
IMPLEMENTED-with-placeholders** — every proposed number below ships as
an `OWNER_TBD_*` constant in `contracts/PointsSystem.sol` (header
block lists them all) and NONE is a ruling yet; the owner rules before
launch. **S3 (family-template money layer) is now DONE for the first
aligned template, `VenueVault` (was `CuratorVault`):** the compat
placeholders are GONE — it passes the honest time-weighted skin ratio
`(bond + own-share value) / managed TVL` (L1) and the realized gain
ratio (L3 earn-back); the loss bridge is wired (settle-loss →
`reportCuratorLoss` + `CuratorRegistry.slashOnLoss` pro-rata bond slash,
plus the redemption-incident `slash()` now also forfeits points); and
the fee-first-loss buffer (G, curator leg only) defers the curator fee
`VESTING_EPOCHS` epochs, absorbing losses before user principal. The
per-epoch numbers stay OWNER-TBD. Full spec:
`specs/verbose/03-auxiliary-economic.md` §6.4ter.

| Param | Proposed | Implemented as (S2) | Notes |
|---|---|---|---|
| K (vesting + buffer epochs) | 3 (90d) | `OWNER_TBD_VESTING_EPOCHS = 3` | longer = stronger deterrent, worse curator cash flow |
| Skin floor to earn RiskManager weight | 1% of managed TVL | `OWNER_TBD_SKIN_FLOOR_WAD = 1e16` | below floor: fee still paid, points = 0 |
| Skin multiplier cap / target | 2x at ≥10% skin, sqrt curve | `OWNER_TBD_SKIN_TARGET_WAD = 1e17`, `OWNER_TBD_SKIN_MULT_CAP_WAD = 2e18` | concave so marginal skin always helps but can't be farmed. NOTE for the ruling: the formula gives ~1.32x AT the floor (§2's prose "1x at the floor" is approximate — the formula, implemented verbatim, is what ships) |
| Drawdown discount cap (L3 floor) | max 75% discount | `OWNER_TBD_DISCOUNT_CAP_WAD = 75e16` | anti-underwater-gambling guard |
| L3 loss-score DECAY per epoch | 50% | `OWNER_TBD_LOSS_DECAY_WAD = 5e17` (lazy; loop capped at 32 epochs, residual sub-economic) | clean-epoch half-life: full recovery in ~3-4 clean epochs |
| L3 SLOPE | 5x (1% realized loss ⇒ 5% discount) | `OWNER_TBD_LOSS_SLOPE_WAD = 5e18` | with cap, 15% loss saturates the discount |
| Fee-buffer scope (G) | curator leg only | SHIPPED in `VenueVault` (S3): curator leg buffered, FIFO epoch buckets, `withdrawBufferedFees` after `VESTING_EPOCHS`; affiliate leg still pays immediately. `DiscoVault` (S5) carries a CDT-denominated twin (`withdrawBufferedCdtFees`, same clock) that VESTS ONLY — no first-loss draw (losses are MBRN, no conversion venue) | alternative: include affiliate leg |

## 6. System boundary and the equilibrium strategy (owner framing 2026-08-23)

"Wrappers are only within the system because we can decide to only pay
the correct template in points — but anyone can create a contract that
deposits into the protocol." The perimeter, stated exactly:

- The base system controls what it PAYS (emissions) and what it GRANTS
  (transmuter draw capacity, redemption-queue rank, listing). It cannot
  prevent rogue aggregation — a rogue wrapper is just a large depositor.
- Rogue wrappers CAN harvest Lender-class emissions on pooled deposits.
  Tolerable by construction: Lender weight is proportional to revenue ∝
  capital — wrapping aggregates but cannot amplify it. Whether a rogue
  wrapper forwards points (or abuses the sacrifice toggle with its
  users' yield) is a wrapper-vs-its-own-users matter, disciplined by
  competition, not by us.
- RiskManager-class emissions, draw capacity, and redemption protection
  remain template/listing-gated — the alignment conditions (L1-3) are
  the PRICE of the subsidy, not a rule rogues can break.

STRATEGY: don't rely on informing users — make the aligned template
individually rational for depositors, so the market enforces alignment:
- TEMPLATE OBLIGATION (new requirement): Lender-class points
  PASS-THROUGH to end users pro-rata, in template code — the guarantee a
  rogue wrapper can only make trust-me.
- Fee caps + gated increases, fee-first-loss buffer (G), and
  redemption-queue protection are likewise template-level user
  guarantees.
- App disclosure (APP-INTEGRATION-NOTES §3) accelerates this
  equilibrium; it does not carry it.

RULED (owner, 2026-08-23): consolidate all management into THREE named
wrapper families from audited templates — VenueVault (was CuratorVault,
renamed), DiscoVault (pools LtvDisco deposits; manager
acts once on the pool — fixes the per-user-state gas problem),
TrancheVault (generalizes LqBidderVault) — and DELETE per-user
management from the base organs (LtvDisco manager field + fees;
Transmuter transmuterManager + its dead fee). L1-3+G apply once,
uniformly, at the family layer. The Lender-points PASS-THROUGH template
obligation is also RULED (same date): family templates claim their
Lender-class MBRN and distribute it pro-rata to their end depositors in
template code. §5 parameters remain OWNER-TBD — build with clearly
marked placeholder constants and ask before launch.

STAGE STATUS (2026-08-27):
- Stage 1 (consolidation prep): DONE — per-user management deleted from
  LtvDisco + Transmuter (commit a215615, "wrapped-family consolidation
  stage 1").
- Stage 3 (VenueVault as the first ALIGNED family template): DONE — the
  `CuratorVault` → `VenueVault` rename plus honest skin (L1), the loss
  bridge (L2/L3 `reportCuratorLoss` + `CuratorRegistry.slashOnLoss`
  pro-rata bond slash; the redemption `slash()` path also forfeits
  points), and the Gearbox fee-first-loss buffer (G). DiscoVault +
  TrancheVault inherit the same L1-3+G surface next.
- Stage 4 (extract the alignment machinery into an abstract base): DONE —
  `contracts/vaults/AlignedVaultBase.sol` (`is ERC4626`) now holds the
  family-generic L1-3+G surface (owner/curator roles + fee-declare flow +
  affiliate leg; the time-weighted skin accumulator; the realized-loss
  bridge `reportCuratorLoss` + `slashOnLoss`; the fee-first-loss buffer G;
  the settle-time 4-arg `awardCuratorFee`), and `VenueVault` is now `is
  AlignedVaultBase` carrying venue-specifics ONLY (venue whitelist/rotation,
  the `declaredRate` protocol split, redemption plumbing, CDT buffer,
  `idleLedger`), filling the base's virtual seams (`_managedTVL`,
  `_creditBacking`/`_debitBacking`/`_checkBacking`, `_guardTransfer`,
  `_requireFeeWithinCap`, `onlyOwner`/`onlyCurator`). BEHAVIOUR-IDENTICAL:
  the 60-test VenueVault suite is unmodified and green; every contract
  shrank (VenueVault runtime 20,224→20,128 B; RuleVaultFactory 24,567→24,436
  B, back off the 9-B EIP-170 margin). A `MockAlignedVault` fixture
  (`test/AlignedVaultBase.t.sol`, 11 tests) proves the base in isolation so
  DiscoVault (S5) + TrancheVault (S6) inherit a proven root. Full spec:
  `specs/verbose/03-auxiliary-economic.md` §6.4quater; SPEC_MAP row
  `VVT.port.aligned_vault_base`.
- Stage 5 (DiscoVault, the pooled-disco family template): DONE 2026-08-27
  — `contracts/vaults/DiscoVault.sol` (`is AlignedVaultBase`, asset =
  MBRN, the LtvDisco deposit token): curator books pooled backing
  deposits (`openBacking`/two-step `requestBackingWithdraw`+
  `syncBackingWithdraw`, LTV-band slot wrappers); `depositLossIndex`
  haircuts surface via `settleLoss` into the inherited loss bridge; the
  CDT revenue stream carries the curator fee (CDT FIFO buffer, VEST-ONLY
  — see §4 P2) with the affiliate leg + sacrifice fold-back, and the
  depositor remainder streams as CDT dividends (MasterChef accumulator).
  The Lender-points PASS-THROUGH template obligation is live:
  `claimLenderPoints(epochs)` claims the vault's own Lender-class MBRN
  (PointsSystem UNCHANGED — the vault calls `claim` itself) and
  `collect()` pays users pro-rata, settle-on-mint/burn wash-proof.
  `DiscoVaultFactory` (VenueVaultFactory shape) is the listing gate via
  the new `CuratorRegistry.addFactory` multi-factory extension
  (launch-window owner op, renounce freezes); DiscoVault self-classifies
  redemption-INCAPABLE (`redemptionCapable() == false`) so the engine
  walk skips the MBRN-denominated vault it could never serve. Full spec:
  `specs/verbose/03-auxiliary-economic.md` §6.4quinquies; SPEC_MAP rows
  `DVT.port.*`, `CRG.port.multi_factory_listing`. TrancheVault (S6) is
  the remaining stage.

## 7. Explicitly out of scope (structural, not incentive)

Tail losses beyond skin + bond + buffer + unvested points (limited
liability — capped by AUM/venue caps and audited templates, not priced);
correlated-underlying risk invisible to on-chain metrics (template/
listing layer); depositor APY-chasing (App disclosure — see
APP-INTEGRATION-NOTES.md §3).
