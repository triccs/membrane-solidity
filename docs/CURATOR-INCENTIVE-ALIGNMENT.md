# Curator Incentive Alignment — L1/L2/L3 + curator-backed venue risk

> **Current integration scope (protocol owner, 2026-09-08).** The current
> `CuratorVault` is the sole external-venue pool; no separate VenueVault is
> compiled or deployed. Its L1/L2/L3 + beneficiary-versioned fee path is implemented through
> an instance-created fixed `CuratorIncentiveFacet` and the namespaced
> `CuratorIncentiveStorage` layout (`contracts/vaults/CuratorVault.sol:573-584`,
> `contracts/vaults/CuratorVault.sol:1098-1106`;
> `contracts/vaults/CuratorIncentiveStorage.sol:4-46`). Historical
> VenueVault-family text below is retained only as design provenance from commit
> `5b24a291`; the current behavior is the single-CuratorVault section in §4.
> `OWNER_TBD_*` numbers remain proposals, not owner-approved launch parameters
> (`contracts/PointsSystem.sol:343-397`).

Owner rulings 2026-08-23: the curator principal-agent problem is unsolved
(confirmed by research — see §1); build the three points levers plus the
Gearbox-style fee-first-loss leg; drawdown discounts must key to REALIZED
PRINCIPAL LOSS only, never price fluctuation; apply to every curator-like
role — curator vaults first, then deployment-vault venue operators, then
Transmuter tranche managers. L6 (stability multiplier) rejected; L4
(risk-priced weight) at most a crude venue cap. The fee-first-loss ruling was
superseded on 2026-09-09: earned fees are not venue-loss capital; curator bond
covers realized principal loss, while funded fees are immediately claimable.

## 1. Problem and evidence (condensed)

The original gap was a convex curator payoff: fee share of realized gains and
points weight on that fee, while allocation loss remained with depositors. The
current CuratorVault prices realized allocation loss through curator bond
slashing, curator-and-affiliate point forfeiture, loss-score accrual, and an
exact incident-basis registry slash (`contracts/vaults/CuratorIncentiveFacet.sol:368-407`;
`contracts/CuratorRegistry.sol:919-949`).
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
- `loss` = REALIZED principal loss ÷ the incident's persistent managed-AUM
  basis, from the loss signals in §3 only. The current CuratorVault fixes that
  denominator at the first impaired retirement for each venue (falling back to
  recorded venue principal only if tracked AUM is zero), so exit fragmentation
  cannot manufacture a larger score. Oracle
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
    on realized loss:   lossScore += loss ÷ incidentBasis
    on realized gain:   lossScore −= gain ÷ managedTVL   (earn-back,
                        floored at 0 — recovery through performance)
    at each epoch close: lossScore ×= DECAY               (the window —
                        a clean curator's discount fades automatically)
    discount = min(75%, SLOPE × lossScore)
  So a discount is escaped two ways: deliver realized gains (fast) or
  run clean epochs (automatic). Precedent for the trailing shape:
  CuratorRegistry's 30-day trailing-payments ring.

### G — fee-first-loss buffer (Gearbox pattern) — SUPERSEDED for CuratorVault
This was the 2026-08-23 proposal. The protocol owner superseded it on
2026-09-09: earned curator and affiliate fees do not cover venue principal loss.
The old design was:
- At settle, the curator leg does not pay out immediately; it accrues to
  a per-vault `feeBuffer` held for K epochs (same K as L2).
- A venue pull that retires impaired shares draws the buffer before the exit's
  final quote and burn. The recovered amount returns to `idleLedger`, and a
  redeem includes that same-pull recovery in the exiting user's assets
  (`contracts/vaults/CuratorVault.sol:778-854`).
- Both curator and affiliate buffer amounts mature after K epochs. Settlement
  may release them, and any caller may crank `withdrawBufferedFees`; funds still
  go only to the stored beneficiaries
  (`contracts/vaults/CuratorIncentiveFacet.sol:205-269,435-468`;
  `contracts/vaults/CuratorVault.sol:1111-1151`).
- This would have changed the curator's payoff at the MONEY layer the way L2 does at
  the points layer; together they create the negative leg incentives
  cannot fake. Interaction with the existing implicit HWM (fees already
  stop while underwater): kept — the buffer covers losses, the HWM gates
  new fee accrual until recovery.

Current behavior uses beneficiary-versioned unfunded and funded fee lots.
Unfunded claims shrink if their supporting marked gain disappears; funded lots
are final and immediately pull-claimable. The curator bond is the money layer
that covers realized venue principal loss. Optional curator-directed
fee-to-bond routing and any points boost remain owner-TBD.

## 3. Role × surface matrix (current CuratorVault verified 2026-09-08;
other-family rows are 2026-08-23 provenance)

| Role | Fee | Skin signal | Realized-loss signal | Points today |
|---|---|---|---|---|
| Current CuratorVault curator | `curatorFeeWad` on realized gain, protocol-first and liquidity-bounded (`CuratorVault.sol:940-1017`) | curator's own vault shares, aged over 90 days and capped down immediately on exit (`CuratorIncentiveFacet.sol:171-175,221-227,413-426`) | measured venue-share retirement below recorded principal; the first loss fixes one vault-wide managed-AUM basis, and cumulative loss survives until all deployed venue principal retires (`CuratorIncentiveFacet.sol:282-407,471-478`) | RiskManager activates automatically when permissionless listing recognizes a canonical primary-factory CuratorVault; extra-factory families remain disabled under this integration (`CuratorRegistry.sol:239-245,533-569`; `PointsSystem.sol:581-690`; `test/CuratorRegistry.t.sol:268-285`; `test/PointsPooledRegistryIntegration.t.sol:120-125`) |
| DiscoVault curator (P2; was "LtvDisco manager" — the per-user manager was DELETED in Stage 1 and this population now lives in the pooled `DiscoVault` template, S5) | `curatorFeeWad` on claimed CDT revenue (`processRevenue`; the historic "managerFee bps on claimed revenue", CDT-denominated by construction) | base L1 accumulator: (registry bond + time-weighted own shares) ÷ managed MBRN TVL | `depositLossIndex` haircuts on the vault's pooled book — genuine principal loss → `settleLoss` → base loss bridge (forfeiture + pro-rata bond slash) | RiskManager (fee value); Lender-class accrues to the VAULT and passes through to end depositors (`claimLenderPoints`/`collect`) |
| DeploymentVault operator | NONE (keeper fee only, to arbitrary keepers) | none | none | none |
| Transmuter tranche manager (native `transmuterManagerFee` was DECLARED BUT DEAD — DELETED in Stage 1; population now lives in the pooled `TrancheVault` template, S6) | `curatorFeeWad` on REALIZED CDT appreciation at settle (the depositor economics — `total_staked` rebases up via `addRevenue`; base `_settleCuratorLeg` used DIRECTLY since asset==gain token==CDT) | base L1 accumulator: (registry bond + time-weighted own shares) ÷ managed CDT TVL | waterfall haircut on `total_staked` (in place) surfaces as the ρ-quoted `previewSettledBalance` delta → `settle()` → base loss bridge (forfeiture + pro-rata bond slash); base CDT G buffer first-loss absorbs (loss denom == buffer denom) | RiskManager (fee value); Lender-class accrues to the VAULT (`awardLenderRevenue` on exit-realized appreciation) and passes through to end depositors (`claimLenderPoints`/`collect`) |
| Rule vaults (LqBidder etc.) | via CuratorRegistry listing | = VenueVault population | = VenueVault population | = VenueVault population — NOTE: the ALIGNED generalization of the LqBidder tranche model is `TrancheVault` (S6, full L1-3+G); the zero-discretion LqBidderVault stays as-is beside it (no owner, no fee, no curator — nothing to align) |

Checked and NOT curator-like: RevenueDistributor sinks (set-once wiring,
no discretion), LtvDisco route/cap voting (self-stake-weighted only).

## 4. Per-population application

**P1 — current CuratorVault curators (IMPLEMENTED 2026-09-08, full stack).**
Each vault creates one fixed `CuratorIncentiveFacet`; its address is written
once into namespaced storage so constructor immutables remain byte-identical
across factory families. The vault invokes it
only by `delegatecall`, and the facet rejects direct calls through its immutable
`SELF` guard (`contracts/vaults/CuratorVault.sol:573-584,1098-1106`;
`contracts/vaults/CuratorIncentiveFacet.sol:32-73`). All facet state lives at
`keccak256("membrane.curator.vault.incentives.v1")`, outside CuratorVault's
ordinary storage layout (`contracts/vaults/CuratorIncentiveStorage.sol:4-46`).

Listing remains permissionless for factory-recognized instances. A vault
recognized by the primary CuratorVault factory receives RiskManager authority
automatically on listing; no owner approval or disable switch exists. Instances
recognized only through an extra factory can share registry AUM and discovery
plumbing but remain outside this incentive model. Pooled-family incentive
integrations therefore require their own later design and do not inherit
CuratorVault authority from generic factory recognition
(`contracts/CuratorRegistry.sol:239-245,533-569`;
`contracts/PointsSystem.sol:581-690,721-735`).

A vault owner proposing a third-party curator does not assign liability or fee
rights: the proposed address must call `acceptCurator`. The same two-step rule
applies when the active curator proposes an affiliate and fee share. Once a
curator or affiliate has accepted, replacement, removal, or self-renunciation
may proceed while venue principal exists. Fee lots snapshot their beneficiaries,
so succession cannot redirect already-earned pay. A queued loss also snapshots
the then-accepted curator and affiliate, so a failing loss dependency cannot
freeze succession or redirect the later retry to a successor. Zero/self first curator
assignment remains immediate
(`contracts/vaults/CuratorIncentiveFacet.sol:77-178`;
`contracts/vaults/CuratorVault.sol:1111-1129,1434-1453`).

Disabling points authority cannot freeze withdrawals, redemption, or loss
processing. Realized loss still slashes the registry bond without reducing
earned fee claims, while the facet omits PointsSystem reports that a
disabled vault is no longer authorized to make
(`contracts/vaults/CuratorIncentiveFacet.sol:368-407`).

Skin is the curator's own vault-share value only. The accumulator moves toward
the live balance over `3 × 30 days`, while a share exit caps it immediately to
the post-burn balance
(`contracts/vaults/CuratorIncentiveFacet.sol:171-175,221-227,413-426`;
`contracts/vaults/CuratorVault.sol:605-614`). The registry
bond is intentionally excluded: `postBond` is permissionless and records only
the vault aggregate, while `completeUnbond` returns released CDT to the vault;
there is no payer-attribution ledger from which to prove curator ownership
(`contracts/CuratorRegistry.sol:521-534,539-584`). The bond remains slashable
capital, but it is not L1 skin.

Supply and withdrawal accounting trusts observed balance deltas, not venue
return values. A deposit measures asset spent and venue shares minted; a
withdrawal measures asset received plus the actual reduction in the vault's
venue-share balance. A principal loss exists only when shares were actually
retired and their pro-rata recorded principal exceeds assets received; mark
declines, `convertToAssets` changes, and failed views do not create a loss
(`contracts/vaults/CuratorIncentiveFacet.sol:282-366`;
`contracts/vaults/CuratorVault.sol:1988-2062`).

The denominator is persistent, not a shrinking exit-time TVL or a per-venue
reset. The first realized loss stores one allocator-measured, vault-wide
`lossSlashBasis`. Every later loss adds to `lossSlashCumulativeLoss` against
that same basis, regardless of venue or exit ordering. The basis, cumulative
loss, and applied slash remain live until `totalVenuePrincipal == 0`; retiring
one venue or receiving principal cover from another does not reset the incident.
The final lossless retirement clears the incident only when no loss batch is
pending; a final lossy retirement clears it only after that batch processes.
This makes the loss score and slash independent of how the deployed book is
fragmented across venues and withdrawals
(`contracts/vaults/CuratorIncentiveStorage.sol:33-39`;
`contracts/vaults/CuratorIncentiveFacet.sol:282-334,368-407,471-478`).

A realized loss is durably queued, then processed as one reverting facet frame:
an exact registry slash and authorized curator and affiliate loss reports both
succeed before `pendingLoss` clears. For each batch,
the incident bond equals the registry's current `bondOf(vault)` plus
`lossSlashApplied`; the target is that incident bond multiplied by cumulative
loss over the fixed basis, and only `target - lossSlashApplied` is due. A bond
top-up during an open incident therefore joins the same historical liability,
while splitting one loss across exits cannot compound a shrinking bond. If any
required step fails, CuratorVault catches the
delegatecall failure and leaves the batch intact for permissionless
`retryCuratorLoss`; no slash, forfeiture, or pending clear can land alone or twice
(`contracts/vaults/CuratorIncentiveStorage.sol:34-39`;
`contracts/vaults/CuratorIncentiveFacet.sol:368-407`;
`contracts/CuratorRegistry.sol:919-949`;
`contracts/vaults/CuratorVault.sol:1148-1159`).

Both the curator and affiliate money legs are sacrifice-adjusted and stored in
bounded fee-lot queues that snapshot both beneficiaries when the gain fee is
recognized. Unfunded lots remain outside shareholder NAV and shrink when their
supporting marked gain disappears. Once liquidity funds a lot, it is final and
immediately pull-claimable; venue principal loss is covered by the curator bond,
not by earned fees. Funding remains blocked while a protocol obligation is
unpaid; a later protocol obligation or pending venue loss cannot claw back or
freeze an already-funded claim. Settlement never pushes a funded fee: each historical
beneficiary claims only its own snapshotted leg, and every bounded claim clears
storage before the single transfer so payout is exact-once. Curator and
affiliate succession may proceed while venue principal or historical fee lots
exist; the successor earns only fees recognized after acceptance
(`contracts/vaults/CuratorIncentiveStorage.sol:17-60`;
`contracts/vaults/CuratorIncentiveFacet.sol:238-271,448-582,650-716`;
`contracts/vaults/CuratorVault.sol:936-1052,1133-1166`).

The queue fields are appended to the existing namespaced layout. On the first
fee or role operation, the facet lazily converts the legacy vested scalars and
four ring buckets into funded lots before allowing a beneficiary change. The
legacy layout did not store per-bucket payees, so migration snapshots the then
active accepted curator and affiliate; the pre-upgrade buffer/position freezes
made those the only roles that could still own the legacy amounts
(`contracts/vaults/CuratorIncentiveStorage.sol:7-60`;
`contracts/vaults/CuratorIncentiveFacet.sol:588-634`).

Withdraw/redeem wrappers process old loss before quoting, realize any loss caused
by the same venue pull, apply its fee-buffer recovery, and only then compute the
final ERC-4626 burn. A terminal redeem or withdraw drains withdrawable or
provably worthless positions, then requires every queued venue's `balanceOf`
read to succeed with zero shares and zero recorded principal before fixing the
terminal quote. Queue removal additionally requires cap zero and the same
readable-zero-share, zero-principal proof; a failed view is not proof of zero.
Any nonzero asset return from a venue without a measured share burn reverts the
delegatecall frame. The redeemer receives same-pull recovery instead of donating
it to remaining holders (`contracts/vaults/CuratorVault.sol:790-855,1395-1427,2002-2019`;
`contracts/vaults/CuratorIncentiveFacet.sol:310-366`).

The public ABI remains on `CuratorVault`. Fee declaration/apply, custody-moving
buffer release, and measured venue supply/withdraw/redeem execute by delegatecall
inside the fixed facet and therefore mutate the vault's namespaced incentive
layout and move tokens from the vault itself. Direct facet calls reject
(`contracts/vaults/CuratorVault.sol:1067-1170,2030-2062`;
`contracts/vaults/CuratorIncentiveFacet.sol:66-73,177-269,282-407`;
`contracts/vaults/CuratorIncentiveStorage.sol:4-46`).

The incentive path is inserted without changing the carry/payment spine.
`settleProtocolPayment` still checkpoints the segmented APR allowance, recognizes
`min(allowance, gain)` exactly once, pays old `owedProtocol` first, carries
unused allowance and its exact remainder, and records only CDT actually moved
to RevenueDistributor (`contracts/vaults/CuratorVault.sol:922-1029`;
`contracts/CuratorRegistry.sol:620-684,798-827`). Curator cash remains behind
the protocol leg, and a failed incentive batch leaves that window's curator
amount in shareholder backing (`contracts/vaults/CuratorVault.sol:946-1017`).
The current share-authorized redemption path charges no φ and withholds no CDT:
the Engine accounts native paired output and canonical CDT service exactly,
returns every unserved remainder to the Transmuter, and leaves a partially or
reverting outer CuratorVault ranked without an aggregate slash
(`contracts/RedemptionEngine.sol:125-177,185-287`;
`contracts/vaults/CuratorVault.sol:1187-1245`;
`test/TransmuterShareRedemption.t.sol:500-596,723-758`). A future
curator-bond-funded φ tripwire for paired-asset deployment remains design
backlog. Its `MAX_PHI_WAD` value has not been ratified or implemented.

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

**P4 — Transmuter native managers → TrancheVault curators (DONE, S6 2026-08-27).**
RESOLVED via option (a)+family-template: the dead `transmuterManagerFee`
field + setters were DELETED in Stage 1, and the tranche-manager
population now lives in the pooled `TrancheVault` template
(`contracts/vaults/TrancheVault.sol`, `is AlignedVaultBase`, asset =
CDT). It generalizes LqBidderVault ("the wrapper IS the depositing
tranche user") with the full L1-3+G stack: the base L1 accumulator
replaces any managerSkin lens; waterfall haircuts on `total_staked`
surface through the ρ-quoted `previewSettledBalance` into `settle()`'s
loss branch → base bridge (L2 forfeiture + L3 score + `slashOnLoss`);
the base CDT G buffer genuinely first-loss absorbs (single-token: loss
denom == buffer denom == CDT). CHOSEN (flagged, and CLEANER than the
S5 fork): the base GAIN path (`_settleCuratorLeg`) is used DIRECTLY —
realized CDT appreciation IS the gain — so no parallel revenue leg is
needed (contrast DiscoVault, whose MBRN principal forced the fork).
The historic option (b) "wire the native fee on native human managers"
was NOT taken: native tranche-managers are not a product goal; the
family template is the whole population.

## 5. Parameters requiring owner numbers

**STATUS 2026-09-09: the current CuratorVault integration is implemented.**
Curator fee and affiliate legs enter bounded beneficiary-versioned claim lots
after each beneficiary's sacrifice ratio is folded back into shareholder
backing. Funded claims are immediately pullable and final; realized venue loss
drives exact incident-basis bond slashing and, when the vault is
incentive-enabled, both beneficiaries' loss reports atomically. The PointsSystem
numerical constants below remain explicitly
`OWNER_TBD_*` proposals; implementation does not convert them into owner rulings
(`contracts/PointsSystem.sol:343-397`).

| Param | Proposed | Implemented as (S2) | Notes |
|---|---|---|---|
| K (vesting + buffer epochs) | 3 (90d) | `OWNER_TBD_VESTING_EPOCHS = 3` | longer = stronger deterrent, worse curator cash flow |
| Skin floor to earn RiskManager weight | 1% of managed TVL | `OWNER_TBD_SKIN_FLOOR_WAD = 1e16` | below floor: fee still paid, points = 0 |
| Skin multiplier cap / target | 2x at ≥10% skin, sqrt curve | `OWNER_TBD_SKIN_TARGET_WAD = 1e17`, `OWNER_TBD_SKIN_MULT_CAP_WAD = 2e18` | concave so marginal skin always helps but can't be farmed. NOTE for the ruling: the formula gives ~1.32x AT the floor (§2's prose "1x at the floor" is approximate — the formula, implemented verbatim, is what ships) |
| Drawdown discount cap (L3 floor) | max 75% discount | `OWNER_TBD_DISCOUNT_CAP_WAD = 75e16` | anti-underwater-gambling guard |
| L3 loss-score DECAY per epoch | 50% | `OWNER_TBD_LOSS_DECAY_WAD = 5e17` (lazy; loop capped at 32 epochs, residual sub-economic) | clean-epoch half-life: full recovery in ~3-4 clean epochs |
| L3 SLOPE | 5x (1% realized loss ⇒ 5% discount) | `OWNER_TBD_LOSS_SLOPE_WAD = 5e18` | with cap, 15% loss saturates the discount |
| Current CuratorVault funded-fee scope (G) | curator + affiliate legs | Both net-of-sacrifice legs snapshot their beneficiaries at recognition. Unfunded lots reserve NAV and shrink with unsupported gain; funded lots are final and immediately claimable. Claims are beneficiary-pulled, bounded, exact-once, and globally junior to protocol obligations. Venue loss goes to curator bond rather than earned fee claims (`CuratorIncentiveStorage.sol:17-60`; `CuratorIncentiveFacet.sol:238-271,448-623`) | current single-CuratorVault behavior; optional fee-to-bond routing and its points effect remain owner-TBD |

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

HISTORICAL STAGE STATUS (2026-08-27, commit `5b24a291`; not the current
single-CuratorVault topology):
- Stage 1 (consolidation prep): DONE — per-user management deleted from
  LtvDisco + Transmuter (commit a215615, "wrapped-family consolidation
  stage 1").
- Historical Stage 3 (VenueVault as the first ALIGNED family template): DONE — the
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
  `DVT.port.*`, `CRG.port.multi_factory_listing`.
- Stage 6 (TrancheVault, the tranche family template — FINAL): DONE
  2026-08-27 — `contracts/vaults/TrancheVault.sol` (`is
  AlignedVaultBase`, asset = CDT, the Transmuter deposit asset):
  GENERALIZES the zero-discretion LqBidderVault ("the wrapper IS the
  depositing tranche user") into an ALIGNED curator-managed vault, and
  is the aligned replacement for the DEAD `transmuterManagerFee` (§4 P4).
  SINGLE-TOKEN: `asset()==CDT==` deposit AND appreciation currency, so
  the base GAIN path (`_settleCuratorLeg`) and the CDT G buffer are used
  DIRECTLY (the buffer genuinely first-loss absorbs — the case the base
  was designed for; contrast S5's vest-only fork). `_managedTVL` =
  idle + Σ_side ρ-quoted `previewSettledBalance` (tithe-respecting);
  waterfall haircuts on `total_staked` surface through `settle()`'s loss
  branch → inherited bridge; realized CDT appreciation feeds the gain
  branch. Curator lever: `moveToJunior`/`moveToSenior` (net-zero
  `requestTrancheUpdate`, vault-is-user auth) + `setVaultSacrifice`
  (vault-as-depositor Class.Lender r — the tithe knob, distinct from the
  curator's own RiskManager fee-sacrifice). Lender pass-through:
  `claimLenderPoints`/`collect` over MBRN (distinct from the CDT asset —
  cleanest same-token separation of the three families); PointsSystem +
  Transmuter + SacrificeLedger all UNCHANGED (delta 0). `TrancheVaultFactory`
  (DiscoVaultFactory shape) lists via a THIRD `addFactory` approval;
  redemption-INCAPABLE (CDT-denominated). Full spec:
  `specs/verbose/03-auxiliary-economic.md` §6.4sexies; SPEC_MAP rows
  `TVT.port.*`.

Historical consolidation checkpoint (2026-08-27). All three named wrapper
families were then live from audited templates, each inheriting the same `AlignedVaultBase`
L1-3+G surface and each carrying the Lender-points PASS-THROUGH obligation:
- **VenueVault** (S3) — protocol venue wrappers; asset = CDT/USDC; gains
  realize in the deposit asset; base gain flow + declaredRate protocol split.
- **DiscoVault** (S5) — pooled LtvDisco backing; asset = MBRN, revenue = CDT
  (TWO tokens) → parallel CDT revenue leg, CDT buffer VEST-ONLY.
- **TrancheVault** (S6) — Transmuter tranche management; asset = CDT (SINGLE
  token) → base gain flow direct, CDT buffer first-loss absorbs.
Per-user management was deleted from the base organs: the LtvDisco manager
field + fees (Stage 1) and the Transmuter `transmuterManager` + its dead fee
(Stage 1). L1-3+G applied once at the historical family layer. Still open in
the current implementation: the §5 numerical parameters (K, skin floor/cap,
discount cap, loss decay/slope) ship as `OWNER_TBD_*` placeholders in
`contracts/PointsSystem.sol` and remain OWNER-TBD — the owner rules the numbers
before launch (`contracts/PointsSystem.sol:343-397`).

CURRENT CHECKPOINT (2026-09-08): the present external-venue topology is the
single `CuratorVault`, with a fixed delegatecall facet and namespaced
storage (`contracts/vaults/CuratorVault.sol:573-584,1098-1106`;
`contracts/vaults/CuratorIncentiveStorage.sol:4-46`). Its factory reconstructs
the exact template creation code from two immutable runtime shards. Each shard
has a leading STOP sentinel, and the factory copies from offset one before
appending constructor arguments (`contracts/CuratorVaultFactory.sol:8-21`,
`contracts/CuratorVaultFactory.sol:57-60,75-88,129-156`). This supersedes the
former single-store description;
CREATE2 prediction and deployed vault bytecode remain bound to the exact full
template initcode (`contracts/CuratorVaultFactory.sol:90-126`).

## 7. Explicitly out of scope (structural, not incentive)

Tail losses beyond skin + bond + buffer + unvested points (limited
liability — capped by AUM/venue caps and audited templates, not priced);
correlated-underlying risk invisible to on-chain metrics (template/
listing layer); depositor APY-chasing (App disclosure — see
APP-INTEGRATION-NOTES.md §3).
