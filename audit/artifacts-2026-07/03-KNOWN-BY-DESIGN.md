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
- **The founder can switch its own 1% skim off and on** (`RevenueDistributor.setFounderSkimOff`, reached
  through `FounderRevenue.setSkimOff`). PORT-ONLY. Owner rulings 2026-12-07 ("Enable the founder address
  to turn off its skim") and 2026-12-09 ("make it a toggle"), board Q189 and Q191. The switch is read when
  revenue is DISTRIBUTED, not when it accrues: revenue that accrued while the skim was off is skimmed if the
  switch is on at the distribution, and `distribute` is permissionless, so anyone can settle an epoch while it
  is off. The founder never receives more than 1% of any revenue. → The toggle itself is by design. The
  distribution-time read is **NOT yet ruled by the owner** (open on board Q261 and Q263): report it as a known
  open item, not as a new finding and not as settled. Break attempt of 2026-12-20: board Q261.

## CapController — CDT external-ratio cap (PORT-ONLY; owner-approved 2026-07-22)

- **`CapController.sol` — the hourly-TWAP + PD control law that ratchets the CDT
  external-ratio deposit cap — has NO Rust counterpart.** No `membrane-core` analogue
  (`cap_controller` / `pd_control` / `external_ratio` do not exist; the nearest Rust
  concept, `risk_engine` `supply_cap_ratio`, is a *static per-collateral* cap, not a
  TWAP/PD ratchet on CDT's external ratio), no `SPEC_MAP.md` row, no Quint spec. It is a
  Solidity-native managed-float mechanism. → Parity audits must NOT flag it as
  missing-Rust drift. Wired LIVE: constructed `DeployFullSystem.s.sol:374`, back-wired
  into Transmuter (`:545`, `require` `:625`), consumed every swap (`Transmuter.sol:1739`)
  and enforced as a deposit gate (`Transmuter.sol:1211-1223`; `cap==0` = free passage
  until the 180-day activation). → Source: owner ruling 2026-07-22; fix `13c33b7` revived
  the always-0 `elapsed` fail-open.

## Cdp supply-cap decimals normalization (PORT-ONLY; added 2026-08-14)

- **Canonical-unit supply-cap enforcement** (`Cdp._enforceSupplyCap` + `_canonicalCapUnits` +
  `assetDecimals` capture in `setAssetToken`) has **no Rust counterpart**: Cosmos denoms are
  uniform-decimal, so Rust `risk_engine.rs:154-207` compares raw units safely; EVM collateral is
  not (syrupUSDC is 6-dec). Absolute caps (`cap > 1e18`) are CANONICAL 18-dec units;
  `SupplyCap.current` stays raw; the ratio basket total is normalized per-asset. The absolute-cap
  mode itself was already a PORT-ONLY extension of the Rust ratio-only design. → Parity audits
  must NOT flag the normalization (or `IERC20DecimalsMin`) as drift from the Rust raw-unit ratio.
  Owner-directed fix 2026-08-14 (supply-cap decimals gate 2 of the LAUNCH COLLATERAL block,
  script/DeployFullSystem.s.sol — syrupUSDC listing). Regression + class detector:
  `test/SupplyCapDecimals.t.sol`.

## LtvDisco / Oracle route selection

- Permissionless asset onboarding + stake-weighted oracle-route voting (top-5 active set) is the
  intended autonomous-collateral model. Source: `specs/AUTONOMOUS_COLLATERAL.md`. (The *stale-vote-
  after-unstake* gap M6 and *spot-liquidity ranking* H12 are real bugs within that model, not
  objections to the model.)

## LtvDisco LTV slots (Q83 / defect R57 — owner ruling 2026-11-13 "Disco obviously needs to be fixed")

Memo: `docs/Q83-DISCO-LTV-SLOTS-DESIGN.md`. The Rust slot ladder is on-chain: a deposit's `slot` is its
LTV vote in whole percent, each (asset, slot) is a share pool, the reading is the stake-weighted mean of
the slots, a slash empties the highest slot first. **Port-plan decision #4 ("slot data lives off-chain")
is REVERSED** — every older note in this repo that cites it for the Disco slot vector is history.
The items below are PORT DIVERGENCES from Rust inside that fix. Items marked *(owner decision pending)*
are built as proposed and are NOT yet ruled; do not cite them as rulings.

- **`queryAverageLTV` does not return the stake-weighted average at once; it glides to it at ≤ 5 pp per
  14 days, and a new asset's first reading starts at `temp_ltv`.** → PORT-ONLY (N4). Rust has no bound
  (`query.rs:613-647` is instantaneous; the Rust CDP does not even read it). Without a bound a stake could
  raise OR cut an asset's LTV in one block. The numbers are the owner-ruled LTV change cap (2026-09-22,
  "It should be a 5% change cap"), which is built in `Collateral` on `master` and is ABSENT from the
  `feat/curator-incentives-integration` line, so on this line the Disco reading carries it. Do NOT flag the
  lag, the `targetAverageLTV` / `queryAverageLTV` pair, or the `Collateral.currentMaxLTV` read inside
  `LtvDisco._ltvReseat` (it runs only while the reading is unseeded, so there is no read cycle).
  Inside an asset's 90-day onboarding window the reading is HELD at `temp_ltv` (`checkpointAt` = the
  window end, a FUTURE timestamp) because Collateral ignores Disco there; do NOT flag the future
  checkpoint or "stake during onboarding does not move the reading" — without the hold the asset's LTV
  steps by up to 32 pp in the block the window ends (R70).
  *(owner decision D-3 pending: keep both glides or one, once the lines are joined.)*
- **Disco revenue is NOT split with the Rust `calculate_slot_weights` formula.** → Rust weights a SLOT
  by `1/√(deposits_above + avg_slot)` whatever it holds (`execute.rs:133-204`); 1 MBRN alone in a slot above
  three 1,000-MBRN slots then takes 31.5 % of the revenue, and one dust slot per empty percent takes 93 %.
  The port applies the same curve PER TOKEN: `share = (√(above+mbrn) − √above)/√total`. Do NOT flag the
  different weights as parity drift; DO flag the Rust formula if that contract is ever reused.
  *(owner decision D-1 pending.)*
- **A bad-debt auction fill slashes the highest LTV slot first, not every depositor pro-rata.** → This
  REPLACES the per-asset `deposit_loss_index` (`specs/BAD_DEBT_WATERFALL.md` §2.2 as written before
  2026-11-13). It is the Rust order (`execute.rs:1789-1807`, SPEC_MAP `DI.inv_bad_debt_slashing_order`),
  applied at the fill because that is where the port slashes. It also removes the additive-index defect
  (board task Q4). *(owner decision D-2 pending: slot order vs pro-rata.)*
- **A slot move takes the WHOLE deposit and keeps its key; `executeLowerLTVMove` is blocked during the
  asset's auction; a move is refused while the deposit has a pending unstake.** → Rust can split a deposit
  (new id for the moved part); the port keeps the key stable because wrapper vaults (`DiscoVault`) book by
  key. Do NOT flag the missing partial move.
- **`depositOnBehalf(asset, 0, …)` does not revert `InvalidSlot`.** → `Acquisition.submitDeposit` forwards
  slot 0 (`Acquisition.sol:421`, it has no slot input). Slot 0 on that path means "no LTV opinion": the
  stake joins the slot at the asset's current average, so it does not move the reading. Every other entry
  point rejects slot 0. *(owner decision D-4 pending.)*
- **`assetTotalVT`, `pendingUnstakeVt` and raw `backingDeposits(key).vaultTokens` are NOT stake measures.**
  → After a slash, one vault token is worth a different amount of MBRN in each slot, and vault tokens of a
  wiped slot epoch are worth 0. Stake reads go through `depositBalanceOf` / `depositVotingBalanceOf` /
  `userBalanceOf` / `voterStakeIn`. Do NOT flag `DiscoCapVoting.committedWeight` for summing effective
  MBRN instead of vault tokens — the old "one loss index cancels" argument no longer holds.
- **`depositLossIndex`, `lastVTRate`, `AssetFullySlashed` are gone.** → A wiped slot bumps its `epoch` and
  restarts 1:1; nothing is permanently unusable. `DiscoVault` reads `completedUnstakePayout(requestKey)`
  (the exact MBRN paid) instead of estimating from the index.
- **⚠ Nuance — still real, not shielded by the entries above:** on this line a position's stored LTV line is
  refreshed only at deposit / withdraw (`Cdp._refreshLtvFromCollateral`), `Collateral` steps from `temp_ltv`
  to the reading at day 90, and the reading drops to `temp_ltv` at once when stake falls below the supply
  floor. `master` closes these with the Collateral glide; this line does not.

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

- **PARTLY SUPERSEDED 2026-09-08 — the old reputation curve is not sufficient
  backing for redemption-exposed CuratorVaults.** `CuratorRegistry` remains a
  PORT-ONLY economic organ, but the owner replaced its bond-free base cap plus
  20%→5% reputation capacity role with an always-on curator-funded φ reserve for
  Transmuter eligibility. The required reserve is proportional to tracked AUM,
  does not fall when the vault rate rises, and has a fourteen-day withdrawal
  wind-down. Existing slash-cap and bucket-width rulings are unaffected unless
  separately amended. The current curve code is non-conforming and must not be
  defended as known-by-design. → Source: `specs/CAPITAL_LOSS_SURFACE.md` HP-A2;
  `docs/CS3-PHI-APR-IMPLEMENTATION.md` "Post-checkpoint owner rulings".

- **`CuratorVault` looks like copied MetaMorpho / Morpho Blue code.** → It is a *reimplementation from
  the SHAPE description only* (`docs/CURATOR-LAYER-MAPPING.md`, "reimplement-don't-fork"), NOT forked GPL
  code: ERC-4626 over venue-address-keyed wrappers, non-transferable shares (house rule), virtual-share
  inflation defense via decimals offset (no dead-deposit seed), net-zero reallocate, gains-only
  standardized profit tracker (zeroFloorSub — no charge on loss), permissionless `settleProtocolPayment`,
  CDT buffer, in-place `serveRedemption` swap. → Source: HP-3/11/30/34/38c; CURATOR-LAYER-MAPPING adopted
  shapes.

- **`CuratorVaultFactory` is a CREATE2 factory backed by an immutable init-code store — it does
  NOT mint proxies and does NOT run the funded conformance probe that `DeploymentVaultFactory` runs.**
  → `CuratorVault` is CONSTRUCTOR-based and fully immutable (no `initialize`, no proxy, no UUPS/clone,
  no upgrade path). Added 2026-09-08: the factory constructor creates a runtime container whose bytes
  exactly equal `type(CuratorVault).creationCode`; deployment copies those bytes, appends constructor
  args, and executes CREATE2 from the factory itself. This removes template initcode from the factory
  runtime without changing deterministic addresses or deployed vault code. There is no post-deploy
  state to probe, so constructor-immutability + the template
  audit cover what the DeploymentVault probe covers for its *upgradeable proxies*. `isFactoryVault` is a
  deliberate ALIAS of `isCuratorVault` so `CuratorRegistry`'s committed `IFactoryView` gate points at
  THIS factory (curator vaults are constructor-based; the clone/UUPS `DeploymentVaultFactory` shape does
  not fit — scaffold-consistent resolution, docs/W2-SCAFFOLD.md M2). Do NOT flag the "missing probe" or
  the alias as an inconsistency with `DeploymentVaultFactory`. → Source: HP-52 template model; W2-SCAFFOLD.

- **`CuratorAllocator` and registry `trackedAum` have no Rust analogue (added 2026-09-08).** → PORT-ONLY
  owner T3/T18 routing: all counted curator capital enters through the immutable allocator, while
  nontransferable vault shares remain owned by the actual user for coverage and recall. The allocator
  measures only canonical CDT/paired-asset flows; ordinary exits and LE recalls atomically debit the
  conservative principal cost basis and registry AUM. Direct CuratorVault deposits fail closed, and
  recall-side registry debit is O(1), leaving discovery caches dirty until a permissionless refresh.
  Do NOT flag the extra organ, direct-deposit restriction, or last-settled cache as parity drift.
  → Source: `specs/CAPITAL_LOSS_SURFACE.md` HP-A21; `specs/SPEC_MAP.md` CV.port.tracked_aum.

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

- **SUPERSEDED 2026-09-08 — do flag the current vault-side φ shortfall.** The
  earlier implementation charged CuratorVault depositors by delivering less CDT
  than the USDC served. The owner rejected that funding source. The replacement
  is a curator-funded tripwire: every redemption-exposed vault continuously
  reserves enough bond for one full-AUM φ charge, independent of its current
  rate; the first assignment during an under-avoidance episode debits the bond,
  sends CDT directly to the Transmuter lender pool, and raises the vault's
  effective rate floor to the observed avoidance rate. The same underpayment
  episode cannot charge again, and an underlying venue failure receives its own
  twelve-hour timeout. The current code remains non-conforming until the
  replacement and its detectors land. → Source:
  `docs/CS3-PHI-APR-IMPLEMENTATION.md` "Post-checkpoint owner rulings"; HP-A20.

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
  intentionally settable-but-zero. **G10 (WIDENED 2026-09-19, SCA-L11):** `onlyLiquidator` now covers
  EVERY mutator on the contract except `seedVirtual` — not just the value-moving liquidation paths
  (liquidateNative/Profile, liquidationEvent) but also `registerProfile` / `deposit` / `seedNative` /
  `fundPot` / `reelect`. **The previous text here — "registration + deposits stay permissionless" — was
  WRONG and is the blessing SCA-L11 disproved.** It rested on the never-overstate invariant, which did
  hold; but registration also writes `slotRegistry` / `slotProfileTotal` / `legActive`, which the
  PRODUCTION Transmuter seed leg shares via `_placeSeedLeg` under the same `C = 32` cap and the same
  displacement-by-size rule. An unfunded address could therefore evict the protocol's own liquidation
  backstop from a chosen `(asset, tier)`, permanently — an AVAILABILITY defect that a never-overstate
  argument cannot see. Proven by `test/regression/N12LqProfileSeedEviction.t.sol`, fixed by the gate,
  and the same file now pins the refusal. Its never-overstate safety remains proven by the Foundry
  invariants mirroring the Quint model (the fuzz handler is wired as `liquidator`, so no invariant went
  vacuous). Do NOT flag the zero pot seam / zero liquidator as an incomplete wire (W6 wires both).
  → Source: HP-50/51/52/52b/53/54; §A9/§A11; gap G10; `docs/HP54-GAS-REPORT.md`; SCA-L11 in
  `docs/SPLIT-CONTRACT-AUTHORIZATION-SWEEP-2026-09-17.md`.

## Curator layer — W5 (PORT-ONLY; added 2026-07-22)

Deposit-pro-rata supply-cap voting — **no Rust / CosmWasm analogue** (honey-pot redesign,
`docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md` §A7 HP-41). Parity audits MUST NOT flag as drift.

- **`DiscoCapVoting` is a SEPARATE contract that READS LtvDisco (deposit weights + lock state) and WRITES
  a computed supply cap into the CDP through a new `Cdp.setVotedSupplyCap` seam; LtvDisco's bytecode is
  unchanged.** → PORT-ONLY HP-41. It is separate BY DESIGN, not an oversight: LtvDisco is EIP-170-red and
  has NO on-chain per-entity proposal storage or depositor enumeration (the Rust per-slot vote vector lives
  off-chain, port plan decision #4, `LtvDisco.sol:234-235`), so the proposal ledger + append-only voter set
  live in `DiscoCapVoting`. The applied cap is the deposit-weighted average of live proposals (Σ w·cap / Σ w,
  mirroring `LtvDisco.targetAverageLTV` — a true stake-weighted average only since Q83, 2026-11-13; before
  that `queryAverageLTV` was `MBRN/VT` and this sentence was wrong — and `CuratorRegistry.avoidanceRate`). Do NOT flag the extra contract,
  the CDP seam, or the off-chain-fed voter set as missing-Rust or an incomplete wire. → Source: HP-41; §A7.
  AMENDED 2026-11-23 (register R136): "LtvDisco's bytecode is unchanged" and "append-only voter set" no
  longer hold. LtvDisco calls the vote on deposit changes (`capVoteHook`, SET-ONCE), and the voter set
  is deleted: the vote keeps running sums per LTV slot. See the R136 entries near the end of this file.

- **A fresh or exiting deposit confers ZERO cap-vote weight; EVERY cap move — up OR down — is bounded by a
  continuously-accruing glide allowance; and a voted value above `MembraneConstants.SUPPLY_CAP_SANITY_BOUND`
  is silently capped, never applied verbatim.** → The four HP-41 guardrails: (a) `committedWeight` counts
  only deposits aged ≥ `COMMITMENT_PERIOD_S` (14d) and subtracts pending-unstake VT — a whale cannot
  deposit→vote→exit; (b) **CONTINUOUS SYMMETRIC GLIDE** — `DiscoCapVoting._glideToward` moves the live CDP
  cap toward the voted average by at most `prior · MAX_CAP_MOVE_PER_PERIOD_WAD (20%) · elapsed /
  GLIDE_PERIOD_S (7d)`, identically in BOTH directions, with `elapsed` clamped to `MAX_ACCRUAL_S` (one
  period). There is NO cadence gate and NO `EpochNotElapsed` error — `applyCap` is freely callable by anyone
  at any time and simply moves by whatever has accrued (zero elapsed ⇒ zero movement, returned quietly);
  (c) `SUPPLY_CAP_SANITY_BOUND` is an OVERFLOW-SANITY bound (`type(uint128).max`), NOT an economic ceiling —
  clamped in `DiscoCapVoting` AND re-enforced in `Cdp.setVotedSupplyCap` (defense in depth); (d) the HP-40
  skin metric (`FrontendLens.managerSkin`) is emitted in `CapVoted` and returned by `voteOf`, so a cap vote
  is never read without the proposer's skin. `Cdp.setSupplyCapVoter` is SET-ONCE and the seam reverts
  `NotSupplyCapVoter` while unwired. Do NOT flag the zero-weight-fresh-deposit, the RATE-LIMITED DECREASE,
  the no-op early return in `applyCap`, the absence of a cadence gate, or the `MAX_ACCRUAL_S` clamp as bugs
  — they are the mitigation. → Source: HP-41 (a)-(d); §A7; `specs/CAPITAL_LOSS_SURFACE.md` HP-A11.

- **OWNER RULING 2026-07-25 (SECOND, SUPERSEDING) — the cap is a CONTINUOUS SYMMETRIC GLIDE.** Owner,
  verbatim: *"shouldnt it work like the LTVs that accrue overtime. I dont think we can make the decreases
  instant, if the manager wants to exit they're gonna have to withdraw. Any instant changes make the
  mechanism risky and having slow accrual simply means managers can't vote near the edge of risk in the
  first place."* This REVERSES the asymmetric clamp shipped earlier the SAME DAY in `c6c7fed` (see the
  superseded entry below). Rationale, so nobody reinstates instant decreases: (1) **the cap was never the
  risk-EXIT tool — WITHDRAWAL is.** Cutting a cap only blocks NEW borrowing; it does not touch a single unit
  of existing debt, so the "instant crisis response" the asymmetry bought was largely illusory. (2) **Instant
  movement in ANY direction is a WEAPON** — vote low, fire the cut, revote high. (3) **Slow movement in BOTH
  directions is the DISCIPLINING mechanism**: if you cannot yank a cap back, you do not vote near the edge of
  risk in the first place. The precedent CITED on 2026-07-25 was `LtvDisco.queryAverageLTV`, described as a
  PURE VIEW where the LTV *is* `assetTotalMbrn / assetTotalVT` — continuous, no epoch, no apply step.
  (CORRECTION 2026-11-13, Q83: that view was never a vote — it read 90 % for every unslashed asset, defect
  R57. Since Q83 the Disco LTV is a stake-weighted slot vote with its OWN explicit 5 pp / 14 d rate limit,
  for the same reason the cap has one.) Caps
  need an EXPLICIT glide because a cap vote has a degree of freedom the LTV lacks: the WEIGHT is
  capital-bound (14-day cooldown to exit) but the VOTED NUMBER is free, so it can flip without moving any
  capital. The property this buys: **the applied cap is a TIME-INTEGRAL of the vote** — voting hard,
  cranking, and reverting moves the cap by one tick of elapsed allowance (measured: a 75%-weight voter
  swinging to ~0 and cranking one hour later moved the cap 0.119%). Only SUSTAINED conviction moves a cap.
  Two clamps are load-bearing and must not be removed: `MAX_ACCRUAL_S = GLIDE_PERIOD_S` (idling a year must
  not bank a year of allowance for one jump) and the `applied == prior` early return — now a CORRECTNESS
  guard, not an anti-grief one, because stamping on a no-op would DISCARD accrued allowance and let anyone
  freeze a cap by spamming. The ceiling ruling from the first 2026-07-25 entry STANDS and is now stronger:
  nothing can jump in either direction. Do NOT re-introduce instant decreases, a cadence gate, or an economic
  ceiling. → Source: dated owner ruling 2026-07-25 (second); HP-41 (b)/(c); §A7.

- **SUPERSEDED (same day, 2026-07-25) — "asymmetric clamp and drop the ceiling."** Recorded for provenance
  only; the clamp half was reversed hours later by the glide ruling above. Two properties of the ORIGINAL
  HP-41 build were ruled defects: (1) the ±20%/7d clamp was SYMMETRIC, so it rate-limited RISK REDUCTION —
  halving a cap took ~3 epochs (~21d) and a 90% cut ~10 epochs (~70d); the fix made decreases instant and
  un-gated. **That half is DEAD** — see the glide ruling: the cap does not remove existing risk, so buying
  instant cuts was not worth arming the vote-low/cut/revote-high weapon, and the resulting freely-callable
  `applyCap` had to be defended with a cadence-gate carve-out that the glide simply does not need.
  (2) There is NO governance in this system, so the immutable economic ceiling `MAX_SUPPLY_CAP = 1e30` (only
  ≈1e12 whole units of an 18-decimal asset) was a wall nobody could ever move; it was renamed
  `SUPPLY_CAP_SANITY_BOUND` and raised to `type(uint128).max`, where only a bug can reach it. **That half
  STANDS.** → Source: dated owner ruling 2026-07-25 (first, clamp half superseded); HP-41 (b)/(c); §A7.

## Curator layer — W6 Stage 3 (PORT-ONLY; added 2026-07-22, REWORKED 2026-07-24)

Transmuter tranche CDT as VIRTUAL bids INSIDE the LiquidationQueue — **no Rust / CosmWasm analogue**
(honey-pot redesign, `docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md` §A9 HP-46B/47/49/51,
`docs/W6-TRANSMUTER-LIQUIDATOR-DESIGN.md`). Parity audits MUST NOT flag as drift.
PORT-ONLY N4 — the `.qnt` specs are intentionally NOT extended for it.

> **REVERTED, DO NOT RE-PROPOSE.** Commit `6175c3c` built HP-45: a separate cascade step
> `LiquidationEngine._step4b_lqProfileBackstop` with an engine-side 1/5/10% premium schedule
> (`_tierPremiumWad`), running after the whole LiqQueue step. **HP-49 supersedes HP-45**, and the
> 2026-07-24 rework reverted the engine to byte-identical-to-pre-Stage-3
> (`git diff 6175c3c~1 -- contracts/LiquidationEngine.sol` is EMPTY). If a review finds an engine
> cascade step, a `_tierPremiumWad`, an `ILqProfileBackstop`/`ITransmuterBackstop` interface, an
> `engine.setLqBackstop`, or an `LqBackstopRecycled` event, that is STALE ARTIFACT, not current design.

- **`LiqQueue.totalBidSupply(asset)` now reports MORE CDT than the queue physically escrows: escrowed
  native bids PLUS transmuter-backed VIRTUAL depth whose CDT sits in the Transmuter pot.** → This IS
  the W6 seam (HP-49: "its liquidity simply sits in the LQ"). It is deliberately the view the
  LiquidationEngine already uses to size the collateral it seizes (`LiquidationEngine.sol:1542-1545`),
  which is precisely why the engine needs NO change. The virtual component is clamped live to
  `pot × 80%` (`LqProfileRegistry.potUsable`, backed by `TranchePotAdapter.usableCdt`), so the view can
  only ever UNDERSTATE. `escrowedBidSupply(asset)` exposes the pre-W6 number for tooling. Do NOT flag
  "supply > CDT balance" as a solvency bug — the gap is pot-backed and pulled at fill.
  → Source: HP-49/51; `LiqQueue.totalBidSupply` docstring.

- **Inside `LiqQueue.liquidate`, a slot's consumption is split PRO-RATA between escrowed native bids and
  the transmuter's virtual bid, and the virtual leg's collateral does NOT go through the per-bid
  Liquity P/S attribution — it is summed and sent to ONE beneficiary (`lqRecycleSink`).** → F2: the
  transmuter's position is AGGREGATE (pot/share-rate), so there is no per-user bid to attribute to.
  What IS shared is the RATE: `vColl / vFilled == nColl / nFilled` in every slot (the owner's explicit
  requirement — "transmuter held deposits should get collateral splits the same way LQ held deposits
  do"), asserted by `invariant_same_premium_same_prorata_rate`
  (`test/invariants/LqVirtualBidInvariants.t.sol`). The native remainder flows through the UNCHANGED
  `_drainSlot`/`_partialDraw` P/S path. Do NOT flag the single-beneficiary routing as broken
  attribution, nor the pro-rata split as a new priority order — the two legs are PEERS in the slot.
  → Source: HP-44a/46B/49 F2.

- **The premium is the DEPOSITOR'S ELECTION and lives nowhere in code.** → `Transmuter.toggleLqBid(
  asset, junior, amount, tier)` writes the registry `(asset, tier)` slot, which IS the LiqQueue
  `(asset, premium)` slot — mapped 1:1. There is no premium schedule, no owner lever, no
  per-liquidation input; the bound is structural (`LiqQueue.MAX_PREMIUM` = 50 and the queue's per-asset
  `maxPremium`). This satisfies HP-47 "premium fixed/bounded, not discretionary". Do NOT flag the
  absence of a premium schedule as a missing mapping — the reverted HP-45 build was the only thing that
  ever had one. → Source: HP-47/49.

- **The virtual leg draws tranche CDT from the Transmuter pot, and the drawn CDT is "off-book" (it never
  touches the tranche `total_staked`/`vault_token_supply` ledger); the LiqQueue then burns it alongside
  escrowed bidder CDT in ONE burn.** → Intended HP-51 double-dip: the CDT stays in the pot backing
  swaps/exits until a fill, then `drawForLiquidation` moves exactly the fill amount to the QUEUE (the
  wired `liquidationConsumer`; rate-assurance-gated Transmuter-side, but vacuously — the ledger is not
  mutated, so the share rate stays FLAT on the draw). HP-47 JUNIOR-FIRST: junior capacity
  (`trancheStates(asset,true).total_staked`) is drained before senior. The burn is the existing
  LiqQueue STEP-5 burn and is backed by a real debt decrement — the same number is returned as
  `amountReceived`, becomes the engine's `totalRepaid` → `_lastResult.debtRepaid` → `Cdp`'s LIFO drain
  (`Cdp._applyPartialLiquidation`, `contracts/Cdp.sol:2221-2240`). No new BURNER_ROLE grant: the queue
  already held it. Do NOT flag the off-book draw as an untracked leak. → Source: HP-49/51;
  `Transmuter.drawForLiquidation` docstring.

- **`LqProfileRegistry.liquidateVirtual` can return STRICTLY LESS than asked (including 0), and the
  queue silently shrinks that slot's consumption instead of reverting.** → By design: the fill is
  re-clamped to the LIVE `pot × 80%`, so a pot drained by swaps/exits between advertisement and fill
  deflates the fill (partial, NEVER phantom). Understatement is the safe direction. `liquidateVirtual`
  returns 0 rather than reverting on every "nothing to consume" path so an empty slot cannot revert an
  otherwise-good liquidation. Note it deliberately consumes ONLY the transmuter's aggregate seed — NOT
  the batched `liquidationEvent`, which would also sweep the registry's permissionless `seedNative`
  pool and `registerProfile`'d cohorts, none of which is CDT the queue can draw. Do NOT flag the
  under-ask fill as a shortfall bug, nor the unused `liquidationEvent` as dead code (it remains the
  standalone/model surface with its own invariants). NB (2026-09-19, SCA-L11): `seedNative` and
  `registerProfile` are now `onlyLiquidator`, so those cohorts are no longer ARBITRARILY writable — but
  they are still UNBACKED (the contract pulls no token), which is what makes the distinction drawn here
  necessary in the first place. → Source: HP-50/51.

- **The won collateral is NOT auctioned synchronously; it is PUSHED to `lqRecycleSink` (the Auction) and
  the proceeds return through the existing RevenueDistributor→`Transmuter.addRevenue` path
  (epoch-deferred).** → HP-46 Option B, resolved F3, still deferred after the rework because the auth
  wall is unchanged: `Auction.startAuction` auth is `owner | positionsContract | stakingContract`
  (`contracts/Auction.sol:420-423`) and the LiqQueue is none of them, so the sink consumes the
  pre-pushed collateral in its trusted-top-up mode. `LqVirtualFilled(...)` records the fill and its
  collateral for the keeper. With no sink wired (or in accounting-only mode) the winnings are parked in
  the queue's `claimableCollateral` ledger. The `RevenueDistributor`→Transmuter credit hooks being
  Phase-D stubs is a PRE-EXISTING gap, not W6's. A same-block direct-to-tranche path is the documented
  v2 option. Do NOT flag the deferred/keeper-mediated recycle as an incomplete wire.
  → Source: HP-46B; `docs/W6-...-DESIGN.md` F3.

- **The W3 redemption-engine periphery — `UniswapV3SellWallRouter.sellToCdtFrom` (pull-based public
  sale path, `IPhaseD` extension), the `LqBidderVault` frozen-split claim accumulator + permissionless
  `compound()` crank (gain-basis fee) + `claimPending` share roll, and the
  `RuleVaultFactory`/`PassiveVenue4626`/DeploymentVault (AaveV3/USDe) periphery — has NO Rust
  analogue.** → PORT-ONLY by protocol-owner ruling 2026-08-09: rule-vault and router periphery are
  Solidity-side surfaces; parity audits must NOT flag any of them as drift from `membrane-core`.
  Landed in commits `5fd90e8` (router) and `b358875` (vault). → Source: protocol-owner ruling
  2026-08-09; commit bodies of `5fd90e8`/`b358875`.

- **`CuratorRegistry.bucketOf` clamps to `MAX_BUCKET_INDEX = 2000` (rates ≥1000% annualized collapse
  into one top bucket), so extreme realized rates are indistinguishable above the cap.** → By design:
  the cap is the Bug08 fix — an unclamped index lets a dust-AUM vault latch `_maxSeenBucket` near
  1e27 and permanently out-of-gas every bucket walk (registry-wide DoS). The value 2000 is a hard code
  cap (CAP-class), ratified by protocol-owner ruling 2026-08-09. Collapsing runaway rates loses
  nothing for rate discovery: the G4 de-minimis AUM floor already excludes such vaults from setting
  the avoidance rate. Worst-case walk is 2000 slots ≈ 4.2M gas — bounded, within a mainnet block. Do
  NOT flag the top-bucket collapse as precision loss, nor the 2000 constant as arbitrary.
  → Source: `contracts/CuratorRegistry.sol` (MAX_BUCKET_INDEX docstring); `test/regression/Bug08.t.sol`;
  commit `4746847`; protocol-owner ruling 2026-08-09.

- **`CuratorRegistry.slash` attributes slash revenue under an owner-set `servedAssetDenom`
  (`bytes32("USDC")` at deploy) rather than deriving a key from the slashed vault, and skips
  `recordRevenue` entirely (emitting `SlashRevenueUnattributed`) when the denom is unset.** → By
  design, protocol-owner ruling 2026-08-10: the failure a slash compensates is always "failed to
  deliver `RedemptionEngine.servedAsset`" — uniform across vaults — so the served-asset denom is the
  economically correct tranche key. Vault-derived keys were rejected: per G9 a vault's deposit asset
  can differ from the served asset, and no address→denom reverse lookup exists in the port. The prior
  key, `bytes32("CDT")`, was undeliverable by construction (CDT is never its own collateral) and
  permanently stranded ~99% of every slash in the RevenueDistributor's held ledgers. Until USDC is
  onboarded as collateral, slash revenue parks under the USDC key and self-heals via the
  permissionless `flushHeld` — do NOT flag the parking as stranding, and do NOT flag the unset-denom
  skip as lost revenue (the CDT sits at the distributor, visible via the event, attributable once
  configured). Slashing liveness is never blocked by revenue plumbing.
  → Source: protocol-owner ruling 2026-08-10; commit `d798841`;
  `test/RealCuratorRevenueWiring.t.sol` (self-heal lifecycle test).

## Liquidation escrow — W3 (PORT-ONLY; added 2026-08-10, ruling 2026-07-24)

- **`LiquidationEscrow` exists as a standalone token-custody contract with no Rust analogue — the
  Rust `liquidation_queue` custodies its own funds.** → PORT-ONLY by owner ruling 2026-07-24 (quoted
  in the contract header): "We can move the escrow out. That would leave us with the transmuter and
  the liquidation_escrow as the 2 escrow contracts for the liquidation_queue who only handles the
  logic." `LiqQueue` is pure logic (accounting + ordering); every token the bid auction touches lives
  in the escrow — ordinary `submitBid` CDT in `LiquidationEscrow`, tranche CDT for the VIRT legs in
  the `Transmuter` until `drawForLiquidation`. Parity audits must NOT flag the queue's zero-custody
  shape, nor the escrow contract itself, as drift from `membrane-core`.
  → Source: owner ruling 2026-07-24 (verbatim in `contracts/LiquidationEscrow.sol` header);
  commit `59ecf90` ("refactor(lq): extract LiquidationEscrow — queue is logic, custody is external").

## Liquidation insolvency repay target (added 2026-08-24, ruling 2026-08-24)

- **At LTV >= 100%, `LiquidationEngine._getRepayQuantities` targets the FULL debt
  (`repayValue = loanValue`, `creditRepayAmount = totalDebt`) while Rust
  `cdp/src/liquidations.rs:472-473` caps `repay_value` at collateral value.** → Intentional
  divergence, protocol-owner ruling 2026-08-24: the collateral-value cap is correct for a classic
  sell-collateral liquidation, but the port's Step 1.5 venue recall recovers deployed capital that
  is NOT bounded by collateral value, and the port threads every recovery source (recall, LiqQueue,
  sell wall) through a single `repayTarget`. Capping that target at collateral value stranded
  recallable venue capital: recalled CDT counted toward the smaller target and stopped the cascade
  early on insolvent positions, leaving residual debt dangling. The Rust liquidation-engine needs
  NO matching change — its cap only sizes the queue walk + fee base; its venue recall and
  leftover/sell-wall math already work from `total_debt`
  (`liquidation-engine/src/reply.rs:148, 1112-1115, 1166-1172`), so full-debt targeting restores
  the Rust engine's *effective* behavior. Collateral SALES remain holdings-bounded (queue clamps
  `sentColl`, sell wall clamps `collToSell`) and the FEE base remains capped at collateral
  value (Step 9 caps `repayValue` to `collateralValue` before rate application — preserving the
  Rust rs:472-473 fee semantics under the 2026-08-14 fee-ramp rework — with `_applyFeeCap` as the
  backstop). Parity audits must NOT flag the Solidity full-debt target at insolvency as drift
  from `rs:472-473`.
  → Source: protocol-owner directive 2026-08-24; divergence note in `_getRepayQuantities`
  (`contracts/LiquidationEngine.sol`); `specs/SOLIDITY_PORT_GUIDE.md` §CDP/LE Phase B;
  pinned by `test/Stream4/PartialLiquidation.t.sol` (`test_TargetsFullDebt_WhenLtvAbove100`,
  `test_SeizeAll_TargetsFullDebt_MaximizesRecovery`) and `test/Stream4/VenueRecall.t.sol`
  (`test_Insolvent_RecallAloneClosesDebtLargerThanCollateral`,
  `test_Insolvent_PartialRecall_CascadeContinuesToFullDebt`).

## Liquidation fee + modes rework (PORT-ONLY; added 2026-08-14, rulings 2026-08-12..14)

The 2026-08-12 liquidation-parameter study (historical replay + Monte Carlo over 6.5y of 5-min
ETH/BTC data; sim artifacts in the session scratchpad, findings in project memory
`liquidation-gap-research`) drove four deliberate divergences from Rust. All are owner-ruled;
parity audits MUST NOT flag any of them as drift from `membrane-core`.

- **Caller-fee formula diverges from Rust `liquidations.rs:134-138`.** Rust pays
  `current_ltv - avg_max_ltv`; the port pays `min((L - T)/L, FEE_RAMP_CAP)` where `T` is the LTV at
  which the position became LIQUIDATABLE (immediate threshold in delayed mode, `avgMaxLtv` in
  instant mode), plus a basefee-linear gas stipend riding as an equivalent rate.
  → WHY: under the delay window the Rust formula silently mints a base rate of `window x maxLtv`
  on every BrokeWindow fire (fee for delay, not risk), and unbounded it crosses the seize-all
  frontier `L >= 1/(1+f)` in deep drift. The rebased ramp is the Euler-v1 shape (their
  `baseDiscount = fee + (1 - health)`), bounded at 100% by the `/L` normalisation and hard-capped
  at 20%. The fee MUST stay monotone in L (owner ruling 2026-08-14: a declining offer is a broken
  Dutch auction — a keeper who declined at the peak never returns for less).
  → `LiquidationEngine.sol` `_step9_feeTransfer` STEP 2; supersedes remediation LE-D-06's
  Rust-parity formula. This entry IS LE-D-06's replacement ruling.
- **`max_borrow_LTV = max_LTV - 3pp`** (`MembraneConstants.BORROW_LTV_GAP`), where Rust keeps the
  two fields equal. The gap is the partial-liquidation restore hysteresis; the study found it is a
  borrower-churn lever (liquidation count 3.4x lower), NOT a bad-debt lever — bad-debt probability
  is flat in the gap across 0-8%. Owner-ruled 3% (2026-08-12), deliberately NOT Disco-manager-set:
  the setter would not bear its cost (curator moral hazard; Aave/Euler restrict delegated stewards
  to risk-off moves only).
  → `Cdp.sol` deposit/top-up/`_refreshLtvFromCollateral` sites; `lib/Constants.sol`.
- **Per-position instant-liquidation opt-out** (`LiquidationEngine.setInstantLiquidationMode`,
  self-keyed by `_timerKey(msg.sender, positionId)` — no Cdp surface change, no Rust analogue).
  Instant mode = no timer, no window; liquidatable at `L > avgMaxLtv`; same auction fee referenced
  to that line; same gap; same chunk floor. Mode changes refuse while at risk (armed timer or
  `L > avgMaxLtv`) so neither direction can be gamed mid-distress. Note: position OPERATORS cannot
  set the mode (engine does not know Cdp's operator table) — owner-only by construction, accepted.
- **Gas-indexed keeper economics**: stipend `= 20e18 x basefee / 5 gwei` (credit value, no oracle;
  0 at basefee 0 so tests/anvil are unaffected) and effective chunk floor
  `dMin = max(liqDebtMinimum, 50 x stipend)`. Deploy default `liqDebtMinimum` raised 100e18 →
  2000e18 (DeployFullSystem only; constructor default unchanged for test compatibility).
  → WHY: the study's crisis runs (3x vol, $400 gas) showed the auction's arrival depth is set by
  gas/chunk — a $100 chunk floor put keeper breakeven at L~0.99 (the seize-all point, 74% of paths
  terminal-closed); the 50x floor collapsed that to 1.3% with normal-times behavior unchanged.
  Accepted consequence: in gas crises, positions smaller than ~50x the stipend fully close rather
  than partially service.
- **Terminal close is the existing F1 exhaustion path, deliberately.** When collateral cannot fund
  `repay x (1+fee)`, the cascade runs the collateral dry and `_step7_claimUpdate` routes
  `totalDebt - totalRepaid` to the bad-debt waterfall sink in the same call — the position closes,
  never rots. Owner ruling 2026-08-14: "the fee will require pushing the position into bad debt
  sometimes but we need to do that — otherwise we get more bad debt by not liquidating at all."
  Bounded on purpose (<= f/(1+f) of the residual slice) beats unbounded by default.

- **SavedByDelay reachability fix (PORT-ONLY divergence-with-justification; owner session
  2026-08-14).** Rust's CDP gates `liquidate` on insolvency (`liquidations.rs:128-130`), making the
  engine's SavedByDelay branch unreachable through the CDP entrypoint — a recovered position's timer
  is stranded armed, and the NEXT band entry classifies DelayExpired (instant seizure, no fresh 8h
  window). The port diverges: `Cdp.liquidate` STEP 2b, when SOLVENT + `engine.hasArmedTimer`, calls
  `engine.clearRecoveredTimer` (bookkeeping-only SavedByDelay: verify recovery, clear timer, stat +
  events — deliberately NOT full `engine.liquidate`, whose Step 1.5 venue recall would persist
  against a healthy position in the synchronous port while Rust's reply-error rolls it back).
  Parity audits must NOT flag `hasArmedTimer`/`clearRecoveredTimer` or the relaxed CDP gate as
  drift. Found by the sensory suite `liquidation-timer/saved-by-delay` (its executable regression).
- **Stale-timer amnesty (PORT-ONLY; owner-ruled 2026-08-15, follow-on to the above).** Because
  solvent liquidate calls revert and carry no fee, an intervening recovery is never observed
  on-chain — `clearRecoveredTimer` alone relies on unincentivized calls. The engine therefore
  treats a timer aged `>= 2x liquidationDelay` as an abandoned episode: cleared in Step 2 and the
  call reclassified fresh (in-band -> TimerStarted restart with a fresh 8h window; above the
  window -> Immediate, so deep breaches gain no delay). The live-episode keeper window
  `[delay, 2x delay)` still classifies DelayExpired (an expired in-band position pays the auction
  fee, so keepers act within one further delay period). Residual unfairness (recovery AND re-entry
  both inside the keeper window) is bounded to one delay period and covered by
  `clearRecoveredTimer`. `LiquidationEngine._step2_collateralAssess` amnesty block; regression
  `test_N1_StaleTimerAmnesty_RestartsWindow`.

## Credit-price source signal — D7 (SOLIDITY-ONLY; added 2026-08-15)

- **`Cdp.CreditPriceSource` enum + `creditPriceSource()` view have no Rust or Quint counterpart.**
  → Added as the remedy for D7, a Solidity-only deploy-wiring hazard with no analogue upstream:
  `cdtDenom` is not a `ConstructorParams` field (`Cdp.sol` `ConstructorParams`) and is not set by
  `initialize(...)`; `setCdtDenom` (`Cdp.sol:1011`) is its only writer, and NO deploy path called it
  before this date. A zero denom does not revert — `_creditPriceForController` skips the oracle rung
  and serves `creditPriceSnapshot` (constructor default `1e18`), which is byte-identical to a healthy
  feed reading exactly peg. The whole system then values debt at a hardcoded 1.0 while presenting as
  oracle-driven. The ladder is deliberately non-reverting (a broken oracle must not DoS borrow-rate
  refresh), so the fix could not be a revert; instead `_creditPriceWithSource` reports the rung
  (`Unconfigured` / `Oracle` / `OracleDegraded`) and the loud failure moved to deploy time. Prices are
  UNCHANGED by tier and nothing in the protocol branches on the source — this is observability, not
  behaviour, so it is not rate/valuation drift. `OracleDegraded` is deliberately distinct from
  `Unconfigured` so the deploy gate does not fire on a healthy system whose feed is circuit-broken.
  Parity audits must NOT flag the enum, `creditPriceSource()`, or `_creditPriceWithSource` as drift.
  → Wiring: `DeployFullSystem._wire` now calls `s.cdp.setCdtDenom(bytes32("CDT"))`; gated by the two
  `require`s in `_assertConformance` (non-vacuity verified: removing the setter call reverts the
  deploy sim with `DEPLOY: cdp.cdtDenom unset -- credit price silently pinned to the peg`).
  → Note the near-miss that hid this: `DeployFullSystem.s.sol:352` and `DeployLiquidationCore.s.sol:148`
  both read `cdtDenom: bytes32("CDT")` a few lines below a `new Cdp(...)`, but both are
  `Auction.Config`'s field, not the CDP's.
  → No Quint parity check applies: `specs/quint/**` has no `cdtDenom` model at all, and the residual
  `cpc_multiplier` / `cpc_margin_of_error` fields there are already adjudicated as spec-side residue,
  not drift (`specs/SOLIDITY_PORT_GUIDE.md:273`).
  → Spec: `specs/verbose/01-credit-core.md` §7.5.1-7.5.2. Regressions: `test_D7_CreditPrice_*` in
  `test/Cdp.t.sol` (4). Found by the sensory loop — D7 in `tools/sensory/hypothesis/DIAGNOSES.md`,
  surfaced because it silently made the `conversion-rate` h1/h2/h9 creditPrice levers vacuous.

## `Collateral.enabled` is display-only — NOT a delisting lever (ruled 2026-09-06)

- **What looks wrong:** every registered asset carries a `bool enabled` (`Collateral.sol`
  `AssetParams`), settable pre-renounce via `updateAsset`, and NOTHING in the protocol reads it —
  no deposit gate, no borrow gate, no liquidation branch. An auditor's first read is "dead
  delisting switch / missing enforcement."
- **Why it's intentional:** verified 2026-09-06 — the only reader anywhere is
  `contracts/lens/FrontendLens.sol:231-234` (`_paramsFor`, UI surfacing); no test exercises a
  disabled asset against an open position; `Collateral._applyConfigChange` (`Collateral.sol:449-453`)
  confirms `enabled` is deliberately OFF the timelocked config path. A functional delisting lever
  would contradict the renounce-and-freeze autonomy design: post-renounce the flag freezes at
  `true` forever, so as an enforcement switch it would be dead weight in the end-state anyway.
  Risk control for a souring asset lives in the levers that actually bind: dynamic LTV via
  LtvDisco (falls toward the disco floor), deposit-voted supply caps (HP-41), and onboarding
  windows. This matches the HP-21 philosophy: display tags de-emphasize, protocol mechanisms gate.
- **Disposition (owner-directed 2026-09-06, absorbed from the pending 'enabled'-toggle chip;
  determination per this evidence):** intended DISPLAY-ONLY. Field comment rewritten in
  `Collateral.sol` so readers stop assuming a delisting lever; no deposit gate added (adding one
  would be a new admin capital-relevance axis needing its own N2 row, for a lever that freezes
  useless at renounce). Parity/security audits must not flag `enabled` as a missing-enforcement
  bug; a proposal to make it BINDING must arrive as a fresh design review, not a "fix".

## Carry-spine coverage-scaled zero-rating + deployment-vault factory wiring (PORT-ONLY; owner-directed 2026-09-06)

- **What looks wrong:** `Cdp._accruePosition` (`contracts/Cdp.sol:4133-4158`) SCALES a position's
  gross interest DOWN — to zero when fully covered — using a coverage figure read from external
  deployment-vault contracts (`_positionCoverage`, `Cdp.sol:4091-4109`), gated by a new SET-ONCE
  factory (`deploymentVaultFactory`, `Cdp.sol:596`) and a per-owner claim map
  (`venueCoverageClaimedBy`, `Cdp.sol:603`). A parity auditor diffing against `membrane-core` sees:
  an interest discount with no Rust counterpart; a `CoverageApplied` event (`Cdp.sol:793`) upstream
  has never emitted; an `ICarryCoverage` / `ICanonicalVenueSource` interface pair
  (`contracts/interfaces/ICarryCoverage.sol`) that no Rust module mirrors; a factory allowlist
  (`canonicalVenue` / `registerCanonicalVenueTarget`) with no upstream analogue; and the whole
  DeploymentVault wrapper family newly wired into `DeployFullSystem._wireCarrySpine`
  (`script/DeployFullSystem.s.sol:715-747`). First read: "the port invented a way to make debt free
  — is this a dropped charge / a broken accrual?"
- **Why it's intentional:** this IS the carry USP's spine, made present-tense true by owner directive
  2026-09-06 (`docs/CARRY-SPINE-DESIGN.md` is canonical; N2 loss rows at
  `specs/CAPITAL_LOSS_SURFACE.md` HP-A16/A17). The Rust protocol has NO zero-rated deployed-debt
  discount — there is nothing to be in parity with; this is an additive PORT-ONLY organ, not a
  divergence from a Rust behaviour. The design is charge-side-safe by construction: (a) coverage is
  `min(claim, deposit principal)` so marked-up venue yield never covers debt (HP-38b: do not rank on
  claims); (b) only `canonicalVenue`-allowlisted, owner-audited underlyings count, killing the
  hostile-underlying mark-inflation and HP-31 shell-vault dodges; (c) the charge uses
  `min(coverage now, coverage at last accrual)` so a mid-window deposit cannot retro-zero-rate the
  elapsed undeployed window; (d) every coverage read is gas-capped `try/catch` — unwired factory,
  revert, or out-of-gas all yield ZERO coverage (full-rate accrual), never a DoS. Net: total cost on
  deployed debt ≤ realized yield, zero cost when yield is zero — negative carry is impossible by
  construction (HP-43(1)). Formalized in `specs/quint/solidity_lift/carry_spine.qnt`
  (`inv_deployed_cost_zero`, `inv_charge_le_gain`, `inv_no_retro_free`, `inv_no_negative_carry`,
  `inv_snapshot_sound`).
- **Disposition (owner-directed 2026-09-06):** intended PORT-ONLY (N4). Parity audits must NOT flag
  as `membrane-core` drift: the coverage-scaled zero-rated deployed-debt discount and its
  `CoverageApplied` event; the `ICarryCoverage` / `ICanonicalVenueSource` interfaces; the
  canonical-target allowlist; or the `_wireCarrySpine` deploy frame. The `setDeploymentVaultFactory`
  SET-ONCE sink follows the settled renounce-and-freeze config philosophy (frozen at renounce like
  `setAvoidanceRateSource`). Non-vacuity is deploy-gated: `_assertConformance`
  (`script/DeployFullSystem.s.sol:1216-1229`) reverts the sim if
  `cdp.deploymentVaultFactory() != dvFactory` or the audited templates are missing, so the discount
  can never ship as dead surface (the pre-2026-09-06 state).
- **Citations / spec:** `contracts/Cdp.sol` (grep `CS-1` / `CS-2`); `contracts/interfaces/ICarryCoverage.sol`;
  `script/DeployFullSystem.s.sol` `_wireCarrySpine`; SPEC_MAP rows `CS.port.*`; verbose specs
  01-credit-core.md §2.A.12/§3.F/§7.9, 04-infrastructure.md §5.1, 00-protocol-architecture.md §10.7.
  A proposal to make coverage bind on ANY non-allowlisted or non-principal-capped basis must arrive
  as a fresh design review, not a "fix".

## CS-3 containment: the DeploymentVault carry surface is DEAD SURFACE (2026-09-07)

**Protocol-owner ruling 2026-09-07, verbatim:** *"We are containing DVs in CVs so we don't need
the LE to be able to see them anymore."*

Under CS-3 containment a borrower never holds a `DeploymentVault` position directly. They deposit
into a listed, `redemptionExposed` `CuratorVault`, which holds DeploymentVaults as ordinary
ERC-4626 venue positions through `venueCap`/`supplyQueue`. Borrower capital reaches the
LiquidationEngine *through* the CuratorVault, which pulls from its DV venues as an LP.
`Cdp.registerDeploymentVenue` therefore hard-reverts `VenueNotCoverageEligible` for anything that
is not a canonical listed exposed CuratorVault, and `registerDeploymentVenue` is the ONLY writer of
`p.deployedTo[]`.

**Consequence — these are now unreachable in production and MUST NOT be reported as defects:**

| Symbol | Why it is dead |
|---|---|
| `DeploymentVaultBase.depositPrincipal` (`:152`) | only consumed by the DV's own `coverageOf` |
| `DeploymentVaultBase.coverageOf` (`:506-511`) | `Cdp._positionCoverage` can only reach a registered venue, and a DV can no longer be registered |
| `DeploymentVaultBase.repayUserDebt` (`:546-633`) | the LE walks `p.deployedTo[]`, which now contains only CuratorVaults |
| `DeploymentVaultBase.pokeCoverageAccrual` / `_pokeCoverageAccrual` (`:185-211`, `:1061-1076`) | reads `venueCoverageClaimedBy[owner][dv]`, which can never be nonzero, so it short-circuits at `positionId == 0` |
| `DeploymentVaultBase._reducePrincipal` (`:1078-1081`) | only called from the above |

**The code is deliberately NOT deleted.** It is audited, tested, and the exact surface a future
"DV curation as a shared vault" feature would re-activate (that feature is DEFERRED by board ruling
T15, not cancelled). Deleting it would have to be re-derived later.

→ **Parity audits and security passes must not flag this surface as drift, dead code, or an
unreachable-code defect.** Verify the containment gate is still in place before rating anything on
it — if `Cdp.registerDeploymentVenue`'s STEP 4b gate is ever relaxed, every one of these becomes
live again and its findings re-open (rule N7).

**Known live defect within the dead surface, recorded rather than fixed:** `_reducePrincipal` is
called with ASSETS (`:424`, `:445`, `:626`), not shares, so under a venue loss principal-per-share
ratchets upward. The CuratorVault layer fixed this with pure pro-rata rounded Ceil; the DV layer was
left as-is *because* it is unreachable. If this surface is ever re-activated, fix that first.

Canonical source: `docs/CS3-CONTAINMENT-DESIGN.md` §3 (ruling C1, and the reversed-then-restored
correction block), §7 (ruling C5).

## Custody / issuer-freeze / blacklist auction (PORT-ONLY — exists only in membrane-solidity; owner ruling 2026-08-25, implemented 2026-08-27)

- **CUSTODY IS DEFAULT-ON WITH NO CONFIG LEVER, and `isCustodiedDenom` is a DERIVED view, not stored
  state** (owner ruling 2026-09-18, plus the same-day follow-on that removed the exemption lever).
  Every denom with a wired `assetToken` is custodied, full stop:
  `isCustodiedDenom(denom) == (assetToken[denom] != address(0))`. Three things look wrong here and
  none are. (1) *"There is no allowlist — every asset is treated as freezable."* That is the ruling,
  verbatim: "we cannot trust depositors or curators to flag an asset as blacklistable, and they may
  not even know — so detection stays abstract and we custody everything." Detection was already
  abstract (`AssetFreezeList` probes the Circle and Tether ABIs and returns not-frozen for anything
  else); custody was the asymmetry. (2) *"There is no way to turn isolation off for an asset that
  turns out not to need it."* Correct, and deliberate — the owner ruled that "there is no need for
  exemptions" and the lever was deleted before launch. The permissive direction is not merely
  expensive, it is ABSENT: no state variable, setter, event or timelock field speaks about custody.
  That also removed a real loss path rather than just a knob (N2 row CU-1): the withdraw/close payout
  source is read from `isCustodiedDenom` BEFORE custody is reconciled, so a true→false flip would
  have paid out of the shared pool while the funds sat in a clone. With the lever gone and
  `setAssetToken` create-once, the predicate is MONOTONIC and that flip is unreachable. (3) *"The
  `assetToken != 0` conjunct means configuration order changes a security property."* It is the whole
  mechanism: `LtvDisco`'s STEP BA-7 (`contracts/LtvDisco.sol:3151`) wires `Cdp.setAssetToken` on the
  autonomous path, so the wire IS the activation and an asset onboarded after `renounceOwnership` is
  custodied with no owner in existence. → **Do not file "custody has no per-asset risk review",
  "default-on is over-broad", or "custody cannot be disabled / needs an emergency opt-out" as
  findings, and do not propose restoring either the opt-in registry or the opt-out exemption.** DO
  file it if a new writer, an unset path, or any owner-drivable conjunct re-enters the predicate —
  that would re-open CU-1's loss path. THE DEFECT THE INVERSION CLOSED, for the record:
  `isCustodiedDenom` had exactly ONE writer, `setCustodiedDenom`, `onlyOwner` and NOT a
  timelocked config field — so post-renounce assets could never be custodied at all. Spec:
  `specs/FROZEN_COLLATERAL.md` §"Default-on custody" and §"CLOSED BY CONSTRUCTION"; N2 rows
  CU-1 / CU-6.

- **The enumeration array `custodiedDenoms` is GONE, and the removal helper walks the POSITION.**
  Looks like a lost index and an O(n) regression. Under default-on there is no registry to enumerate,
  so no array could be maintained; and the walk is strictly cheaper, because a position holds at most
  `MAX_COLLATERAL_ASSETS = 9` entries where the global list could be long and mostly irrelevant. The
  walk is BACK-TO-FRONT because `_removeCustodiedCollateral` splices swap-with-last-then-pop. Since
  2026-09-19 the helper is named `_removeFrozenCustodiedCollateral` (`Cdp.sol:3976`, one call site)
  and additionally filters on `_isFrozenFor(positionId, d)` — see the frozen-only-lot entry below.
  → Do not file "missing denom enumeration" or re-add the push/pop bookkeeping.

- **A blacklist auction sells ONLY the FROZEN entries; the position keeps its healthy custodied
  collateral and is left POOLED afterwards** (PORT-ONLY N4; owner ruling 2026-09-19; closes the
  SCA-L6 amplifier — option (2), CHOSEN and implemented, in
  `docs/SPLIT-CONTRACT-AUTHORIZATION-SWEEP-2026-09-17.md`). `quoteFrozenAuction` used to price EVERY
  custodied entry the position held, frozen or not, because settlement handed the whole clone over
  via `detach`. Under default-on custody that meant ONE Circle blacklisting put a position's ENTIRE
  basket on a permissionless 99%-off block. It now prices only entries where
  `_isFrozenFor(positionId, denom)` is true, and `extractFrozenCollateral` runs three ordered steps:
  EVACUATE every non-frozen custodied balance out of the clone into the CDP's shared pool via
  `PositionCustody.pushOut` (the reverse of the promote's raw-transfer + `syncIn`); remove ONLY the
  frozen entries; then `detach(winner)` and clear `custodyOf`. Four things look wrong and are not;
  three MORE looked fine and were real defects, fixed 2026-09-19 and recorded as (5)-(7).
  (1) *"`observedFrozen` counts toward the lot predicate, so a stale flag can sell a healthy entry."*
  Deliberate, on two grounds: it is the SAME predicate the delivery path uses, so quote and lot are
  the same SET (a narrower quote would sell a winner a basket that is not the basket they get —
  precisely the defect class being closed) — NOTE the same set is not the same MOMENT, and the
  start-vs-settlement half of that is closed separately by `Auction._effectiveFrozenFace`, see (5)
  below — and it is the ONLY detection an unknown-ABI issuer has,
  so excluding it would make such collateral permanently unauctionable and re-open the PHASE-C hole.
  Staleness is bounded by two permissionless cures (`probeFrozen` clears symmetrically, `withdraw`
  clears on the self-heal path) plus `Auction.cancelBlacklistAuction`. (2) *"The position is left
  with no clone after a sale."* That is the already-specified sub-floor POOLED state; its next
  deposit/withdraw/close re-promotes it into a fresh clone. Re-promoting inline was REJECTED on
  purpose: this is an `onlyAuction` settlement tail. A revert there cannot strand a winner's funds
  (their CDT is pulled inside the same transaction, so the buy just does not happen) but it CAN make
  the sale impossible and wedge a position whose lot nobody can take — do not add an unbounded
  external call to it. (3) *"`routeFrozenToBadDebt`'s
  every-entry-frozen guard must now be unreachable."* No: `Auction.concludeUnsoldBlacklistAuction` is
  its sole caller and runs INSTEAD OF extraction, never after it, so no evacuation has happened when
  the guard evaluates and the basket reads bit-identically to the pre-change shape. What DOES change
  is the state a SOLD auction leaves behind — the position keeps healthy entries, which make that
  guard FAIL on a later unsold auction. The REFUSAL is correct — a position with live seizable
  collateral belongs in ordinary liquidation — but the STATE it leaves is an OPEN RESIDUAL, not a
  clean result, and this entry used to call it "correct, not a regression" full stop. The auction
  record wedges: settle is past its window, cancel refuses while the denom is frozen, conclude
  reverts here, and no new auction can open. The guard predates the frozen-only lot; its
  REACHABILITY does not, because before the change a sale left no custodied entry behind, so
  "mixed-healthy AND previously sold" effectively did not arise. It is now the ordinary shape of a
  position that has been through one auction. Not ruled; the plausible cures (conclude retires the
  record without routing, or cancel retires an EXPIRED record regardless of freeze state) are both
  behaviour changes. (4) *"Evacuation uses `pushOut`, which can revert the
  whole settlement."* Chosen over `seize`'s classify-and-continue: an unknown-ABI-frozen entry that
  carries no `observedFrozen` flag reads healthy, its transfer reverts, and settlement reverts with
  it — because the alternative silently hands the winner an entry the quote never priced, at the
  borrower's expense. Nobody is stranded (the bidder's CDT is pulled in the same transaction, so the
  buy simply did not happen) and the cure is a permissionless `probeFrozen`.
  (5) **WAS A REAL DEFECT, NOW FIXED — priced at START, delivered at SETTLEMENT.** This entry
  previously filed it as an accepted residual with the excuse "the whole-clone lot had the same
  start-vs-settle drift, so narrowing the set does not introduce the timing gap." That is FALSE on
  the freeze axis, which is the whole of it: pre-change the quote priced every custodied entry and
  the delivery was the whole clone, so freeze state entered NEITHER side. Putting `_isFrozenFor` on
  both sides is what made them divergeable — and `settleBlacklistAuction` (`Auction.sol:1151`) takes
  only a `positionId`, with no minimum-received, so the bidder paid for N entries and could receive
  M<N with no revert. Exploitable for the price of gas by anyone, and best by the BORROWER:
  `probeFrozen` is permissionless and CLEARS a stale `observedFrozen` on a healthy live probe, so
  they shrink the lot, keep the entry, and still have the proceeds applied to their own debt. FIXED
  (owner-approved): `Auction._effectiveFrozenFace` re-reads `Cdp.quoteFrozenAuction` at settlement
  and both the price view and the settle path decay THAT number — with NO cap against the start
  snapshot (owner ruling 2026-09-19, "charge for what's delivered, simple") — with a
  `NothingToAuction` refusal when the re-read is 0. That zero check is now the ONLY one and sits
  AFTER the re-valuation, on the number actually charged; refusing on the raw snapshot would have
  permanently wedged a lot that quoted 0 during an oracle outage and is worth real money after it.
  INVARIANT: **whenever the delivered lot can be valued at settlement, the winner pays the
  discounted oracle face of the lot ACTUALLY DELIVERED — exactly, not merely at most.** True
  because the charge is `mulRatio(liveFace, 1 - d)` with no cap on either side, and `liveFace`
  comes from the same `quoteFrozenAuction`, over the same `_isFrozenFor` predicate and the same
  live clone balances, that `extractFrozenCollateral` uses two calls later in the SAME transaction
  to decide what stays in the container — so the priced set and the delivered set are one set.
  Exact to `mulRatio`'s floor: at most 1 wei of CDT, never in the buyer's favour.
  (RESTATED 2026-09-19; two weaker forms retired. "The winner can never pay for an entry they do
  not receive" was refuted by a reviewer on the SUBSTITUTION case under the old cap — a priced
  entry A unfreezes, an entry B of equal-or-greater value freezes, the live face does not fall,
  `min` returns the snapshot, and the winner pays the full start price for a basket containing no
  A. "Never pays MORE than the face delivered" was true but ONE-SIDED: it permitted paying
  arbitrarily LESS, which is precisely what the cap did whenever the lot GREW. Under the equality,
  per-entry payment holds again as a corollary, because the charge is derived from nothing but the
  delivered set. The equality is qualified only by the unpriceable case in (8), where there is no
  oracle face to equal and the buyer's `maxPrice` is the bound instead — or, if the snapshot is
  degraded too, settlement reverts.) In `Auction` and not `Cdp` because the CDP's only refund
  channel is `sendExcessTo` — the position owner, i.e. the griefer.
  **THE RESIDUAL THIS ENTRY USED TO ACCEPT IS CLOSED, NOT ACCEPTED (owner ruling 2026-09-19).** It
  read: "an entry that FREEZES mid-auction still travels free" — equivalently, a lot that GROWS is
  charged the smaller start face. The `min` cap that caused it is gone. Its only justification was
  the missing `maxPrice` argument (see (8)); the buyer now states that ceiling themselves, and the
  stand-in was never free — it paid for itself out of the BORROWER's collateral. Do not re-add the
  cap: the growth case is pinned by `test_SCAL6_lotThatGrowsAfterTheStartIsChargedFor`
  (`test/regression/N12BlacklistAuctionSolvent.t.sol`), which the pre-ruling code failed.
  (6) **WAS A REAL DEFECT, NOW FIXED — `observedFrozen` outlived the entry it described.** The flag
  is per-(position, denom) and sticky, and `_isFrozenFor` short-circuits on it BEFORE deriving a
  holder, so a flag left on a sold-away denom is a freeze verdict with no live evidence anywhere:
  the position's next deposit of that denom read FROZEN and was instantly auctionable. Neither
  existing clear reaches it (both `withdraw`'s self-heal and `probeFrozen`'s symmetric clear require
  the denom to still be ON the position). The frozen-only lot is what makes "survives the sale and
  re-deposits" the normal case, so this would have been manufactured on every sale. FIXED:
  `_removeFrozenCustodiedCollateral` deletes the flag as each entry is removed, after the predicate
  has selected it.
  (7) **WAS A REAL DEFECT, NOW FIXED — evacuated amount vs recorded amount.** The evacuation pushes
  the clone's LIVE balance while the surviving healthy entry kept its full recorded `asset_amount`,
  so under a fee-on-transfer token the entry became a claim on the SHARED POOL larger than what the
  pool received, and the next promote would cover the gap with other positions' funds. Pre-change
  this died at settlement because every custodied entry was stripped — so the deposit path's "this
  change inherits that caveat; it does not introduce a new one" was true of the deposit leg and
  false of the tree. FIXED: `extractFrozenCollateral` STEP 1 measures the CDP's own balance delta
  across the `pushOut` and writes `asset_amount` down to it, with the matching
  `collateralRateAssurance` and supply-cap decrements (the pair `closePosition` STEP 6 makes on a
  partial payout) and a splice at zero. No `_enforceSupplyCap` re-check: the decrement only moves
  toward the cap, and a revert in this tail wedges a lot nobody can then take.
  (8) **WAS A REAL DEFECT, NOW FIXED — UNKNOWN PRICED AS ZERO, and buyer consent inferred.**
  `Cdp._resolvePricesView` (`Cdp.sol:5768`) maps every pricing failure to 0 — tripped circuit
  breaker, unsafe/stale feed, missing route, reverting adapter, unset oracle — and
  `quoteFrozenAuction` summed `faceValue` straight over those zeros. A frozen entry whose feed
  degraded between start and settlement therefore contributed NOTHING to the charge while remaining
  frozen, and so remaining in the container detached to the winner: the winner received it FREE, and
  `_effectiveFrozenFace`'s `min` actively selected that shrunken number. ZERO is a legitimate price
  ("worth nothing"); UNKNOWN is not zero, and because every route collapses to the same 0, the fix
  belongs at the consumer and not in any one adapter. FIXED: `quoteFrozenAuction` returns a fourth
  value `bool fullyPriced` (false iff some frozen entry with a non-zero deliverable amount resolved
  to a zero price), and `_effectiveFrozenFace` DISCARDS the live face when it is false — neither floored
  nor blended in. A destroyed balance (`destroyBlackFunds`) does NOT set the flag: it delivers
  nothing, so 0 is a valuation.
  THIRD HALF — **A DEGRADED START SNAPSHOT IS NOT A TRUSTWORTHY FALLBACK EITHER (2026-09-19).**
  `startBlacklistAuction` read the start quote's `fullyPriced` and threw it away, so an auction
  OPENED during an outage stamped an understated `frozenFaceValue` — and, because that snapshot
  also acted as a ceiling, the lot stayed cheap for its whole seven-day window even after the
  oracle recovered. The flag is now stored as `BlacklistAuction.startFullyPriced` (one `bool`,
  packed into an existing slot) and the fallback is conditional on it. The whole rule: live quote
  `fullyPriced` -> charge the DISCOUNTED LIVE FACE of the lot delivered; live degraded + snapshot
  trusted -> charge off the snapshot, the last trustworthy number; live degraded + snapshot
  degraded -> REVERT `BlacklistLotUnpriceable`; always -> revert `BlacklistPriceAboveMax` above the
  buyer's `maxPrice`. The start is still ALLOWED while degraded, because `startBlacklistAuction` is
  the only door into the write-off (`routeFrozenToBadDebt` is `onlyAuction`,
  `concludeUnsoldBlacklistAuction` needs an existing auction) and refusing it would strand the
  position. The revert is deliberate and loud: there is no honest number, a buyer's ceiling bounds
  an over-charge and never an under-charge, and the party losing an under-charge is the BORROWER,
  who is not the caller and consents to nothing here; seven days is room for pricing to recover,
  and expiry routes to the bad-debt cascade. **"WORTH ZERO" AND "CANNOT PRICE" STAY
  DISTINGUISHABLE**: a lot genuinely worth nothing is PRICEABLE (`quoteFrozenAuction` `continue`s
  on a zero deliverable amount before it ever looks at a price, so a destroyed balance and a
  clone-less pooled position return `fullyPriced == true` with face 0), and it is refused
  `NothingToAuction`, which leaves the ZERO-FACE ESCAPE intact; an unpriceable lot never reaches
  that check and reverts `BlacklistLotUnpriceable` one step earlier. Two states, two errors, two
  remedies — never fold one into the other. The public view `blacklistAuctionPrice` PROPAGATES the
  unpriceable revert rather than returning a sentinel, because its contract is "the number
  settlement charges" and settlement charges nothing there; `0` is already taken by the worthless
  lot and `type(uint256).max` reads as a price to any integrator that does not special-case it,
  while a typed revert is catchable and matches the view's existing `BlacklistAuctionNotFound`.
  Pinned by `test_SCAL6_degradedStart_isNotPermanentlyCheapOncePricingRecovers` and
  `test_SCAL6_neitherLiveNorSnapshotTrusted_settlementRevertsAndIsNotAZeroFace`
  (`test/regression/N12BlacklistAuctionSolvent.t.sol`). SECOND HALF: `settleBlacklistAuction`
  took only a `positionId` and inferred consent from a ceiling the buyer never saw — the buyer
  signed an ERC20 allowance and the contract spent whatever the decay curve said at inclusion. It is
  now `settleBlacklistAuction(uint256 positionId, uint256 maxPrice)` and reverts
  `BlacklistPriceAboveMax` before any state is cleared or any CDT moves. A second PARAMETER rather
  than an overload: pre-launch, the ABI break is acceptable, but an overload would have left the
  consent-free entrypoint live for anyone who did not opt in — a SILENT break — whereas a changed
  selector fails loudly.
  ONE RESIDUAL, RECORDED: the `pushOut` revert of (4) is a liveness cost — such a position cannot
  settle a sale until someone probes it. Detectors:
  `test_FrozenOnlyLot_HealthyCustodiedEntryStaysWithThePosition` and
  `test_AfterSale_RedepositIsNotAuctionableWithoutFreshEvidence`
  (`test/UsdcBlacklistAuction.t.sol`); `test_SCAL6_settlementReprice_unfrozenEntryIsNotPaidFor` and
  `test_SCAL6_settlementReprice_fullyUnfrozenLotCannotBeTakenForFree`,
  `test_SCAL6_degradedOracle_unpriceableEntryDoesNotDiscountTheCharge`,
  `test_SCAL6_settleAboveMaxPriceReverts`, `test_SCAL6_settleAtMaxPriceSucceeds`,
  `test_SCAL6_lotThatGrowsAfterTheStartIsChargedFor`,
  `test_SCAL6_degradedStart_isNotPermanentlyCheapOncePricingRecovers` and
  `test_SCAL6_neitherLiveNorSnapshotTrusted_settlementRevertsAndIsNotAZeroFace`
  (`test/regression/N12BlacklistAuctionSolvent.t.sol`).
  → **Do not file "auction sells healthy collateral", "position left without a clone", "stale
  `observedFrozen` widens the lot", "a lot that grows is delivered free", or the start-vs-settle
  drift; the first is fixed, the growth residual and the drift are both fixed by (5), and the other
  two are the recorded design.** DO file the unsold-conclude wedge of (3) — it is open and unruled.
  DO file any re-appearance of a cap against `frozenFaceValue`, of an unconditional snapshot
  fallback, or of a sentinel return in place of `BlacklistLotUnpriceable` — each re-opens (5) or (8).

- **A depositor approves the CDP and NEVER a per-position clone** (PORT-ONLY N4; owner ruling
  2026-09-19, `Cdp.sol:1442`). `Cdp.deposit` used to call
  `IPositionCustody(clone).pullIn(token, msg.sender, amount)` once a position was isolated, and
  `pullIn` does `safeTransferFrom(from, THE CLONE)` — so the depositor needed an allowance against a
  PER-POSITION address that does not exist until the position does and is discoverable only by
  reading `custodyOf`. That integration break is why custody registration was originally deferred
  (commit `74b0c183`); under default-on custody it would have hit every depositor on every top-up.
  Every deposit now pulls from the user to the CDP under the ordinary `approve(cdp)` flow, and an
  already-isolated position has the funds moved into its clone INTERNALLY with the same raw-transfer
  + `syncIn` pattern `_reconcileCustody`'s PROMOTE branch uses (from the CDP's own pool, where no
  allowance exists or should be required). `PositionCustody.pullIn` still exists but the CDP no
  longer calls it — that is dead-by-design, not an oversight. FEE-ON-TRANSFER, the one thing that
  looks new and is not: `credited` is still the balance DELTA the CDP actually received (audit fix
  F4), never the nominal amount, and `syncIn` credits the clone's own landed delta, so a token that
  skims a SECOND time on the internal hop leaves the clone fractionally short of the position's
  recorded collateral. That is exactly the pre-existing FEE-ON-TRANSFER CAVEAT documented on
  `_reconcileCustody`'s promote branch — inherited by this routing, not introduced by it. Detector:
  `test_Deposit_SecondDepositNeedsOnlyACdpApproval` (`test/UsdcBlacklistAuction.t.sol`). → Do not
  file "`PositionCustody.pullIn` is unreachable dead code" or "deposit double-transfers"; do not
  propose restoring the approve-the-clone path. DO file a NEW fee-on-transfer shortfall if it is not
  the documented promote-branch caveat.

- **THERE IS NO POOLED-HOLDER FALLBACK: a custodied denom on a clone-less position reads NOT FROZEN,
  and `probeFrozen` REFUSES it with `NoProbeHolder`** (PORT-ONLY N4; owner ruling 2026-09-19).
  *This entry replaces, and reverses, the one that stood here for one day.* That entry said
  `probeFrozen` "no longer refuses a custodied denom whose position owns no clone" and that
  `_isFrozenFor` "falls back to `address(this)` as the holder", called both REQUIRED to keep
  default-on from narrowing behaviour, and instructed readers not to restore `NoProbeHolder`. **The
  owner reverted both widenings.** `_isFrozenFor` derives the holder as
  `isCustodiedDenom(denom) ? custodyOf[positionId] : address(this)` and nothing else (`Cdp.sol:3601`);
  `probeFrozen` reverts `NoProbeHolder(positionId, denom)` again (declaration `Cdp.sol:741`, revert
  `Cdp.sol:3722`). The reason the old framing was wrong: a pooled verdict is a SHARED verdict, and
  `observedFrozen` is a sticky per-position flag, so ONE issuer action against the CDP's own address
  would have flipped EVERY sub-floor position to frozen — and therefore auctionable at up to 99%
  off — in a single transaction, with `probeFrozen` as the keeper-drivable write side of it. The
  "silent detection gap" the fallback closed is not a gap that matters: `CUSTODY_VALUE_FLOOR`
  ($5, `5e18`) sits deliberately BELOW `DEBT_MINIMUM` (library default `100e18`; the SHIPPED deploy wires `debtMinimum = 20e18`, `script/DeployFullSystem.s.sol:192,394`)
  (`contracts/lib/DeploymentDefaults.sol:51,81`; the dev note at `:77-80` states the property
  outright), so any position carrying debt is always above the floor and always isolated in its own
  clone. Only never-borrowed dust is ever pooled, and dust carrying no debt is not liquidatable in
  the first place, so there is nothing a freeze verdict on it could enable. Were the case ever to
  become reachable it must be handled by ordinary individual liquidations, never by a pooled verdict
  standing in for a per-position one. CONSEQUENCE, recorded deliberately: a pooled position can now
  read frozen ONLY through `observedFrozen` planted by a real engine-gated seizure failure —
  per-position evidence rather than a shared verdict. Pinned by
  `test_Custody_SubFloorStaysPooled_BlacklistNoOp` (`test/CustodyFloorRecycling.t.sol`, whose own
  comment is the ruling: "Otherwise one issuer action against the CDP would flip every sub-floor
  position to auctionable at once") and `test_PoolBlacklist_DoesNotFreezeASubFloorPosition`
  (`test/UsdcBlacklistAuction.t.sol`). → **Do not file "sub-floor positions have a freeze-detection
  blind spot" or "`probeFrozen` refuses a legitimate position", and do not re-propose either the
  `address(this)` holder fallback or the pooled probe leg.** DO file it if any path lets a verdict
  taken against a SHARED address write per-position state.

- **`setUsdcCustodyImpl(address(0))` REVERTS `ZeroAddress`** (PORT-ONLY N4; owner ruling 2026-09-19,
  `Cdp.sol:1109`). Looks like an owner losing a legitimate ability to unwire a component. Unsetting
  the implementation is not a legitimate operation: with custody default-ON it was the ONLY way to
  reach `_custodyMintable() == false` on a correctly-deployed system, and in that state
  `_reconcileCustody`'s promote branch silently early-returns and leaves an above-floor position
  POOLED. That early return (the entry below) exists to keep a MISSING wire from bricking the capital
  path on a mis-deployed system, NOT to absorb a live misconfiguration of a running one. Rejecting
  zero makes the un-mintable state unreachable after a correct deploy, so the early return can never
  hide anything. → Do not file "owner cannot unset the custody implementation".

- **`_reconcileCustody` refuses to PROMOTE when no clone source is wired** (`_custodyMintable()`,
  `REMEDIATION (custody-unmintable)`). Looks like custody silently failing to apply. It is the
  fail-safe direction: default-on made the promote branch reachable for every wired denom, so without
  the gate a missing `usdcCustodyImpl` would revert `CustodyImplUnset` on deposit / withdraw / close —
  a brick on the capital path caused by the ABSENCE of config. The fallback is the sub-floor pooled
  state, which is specified, tested, freezable and auctionable. Production cannot reach it:
  `_assertConformance` makes an unset impl DEPLOY-FATAL. Same stance as the neighbouring
  `REMEDIATION (custody-oracle-outage)` bail. → Do not file "custody can be silently disabled by
  omitting a wire"; file it against the deploy gate if that gate ever disappears.

- **The entire subsystem has no Rust or Quint counterpart.** `contracts/lib/PositionCustody.sol`,
  `contracts/lib/SeizureTransfer.sol`, `contracts/lib/AssetFreezeList.sol`, `Cdp.observedFrozen` +
  `custodyOf` + `isCustodiedDenom` + `probeFrozen`, and the `Auction`
  blacklist-auction lifecycle
  (`startBlacklistAuction` / `settleBlacklistAuction` / `cancelBlacklistAuction` /
  `concludeUnsoldBlacklistAuction` / `routeFrozenToBadDebt`) are net-new port additions. `membrane-core`
  models no issuer that can freeze a holder's balance, so there is nothing to be in parity WITH.
  → **Parity audits must NOT flag any of it as drift.** Source: owner ruling 2026-08-25; merge
  `da7a760b`. Spec: `specs/FROZEN_COLLATERAL.md`, `specs/verbose/01-credit-core.md`.

- **A liquidation deliberately does NOT close a frozen position, and deliberately skips the post-op
  solvency assert on it.** Looks like a missing full-close and a disabled invariant. It is neither:
  the frozen collateral physically cannot be seized, so the cascade takes the seizable collateral and
  leaves the position OPEN holding [frozen entry + residual debt] for the blacklist auction to resolve.
  Asserting solvency there would value the frozen entry at live oracle price and revert the very
  liquidation that made progress. → Do not "fix" `Cdp.liquidate`'s `!frozen` gates.

- **`liquidate` reads the freeze verdict TWICE** (STEP 2.5 and again at STEP 4.4, after the engine
  returns). Looks redundant. It is load-bearing: the STEP 2.5 snapshot predates the cascade and cannot
  see a freeze that the engine only discovers AT the seizure transfer (the unknown-freeze-ABI case,
  which is the entire reason `observedFrozen` exists). Without the refresh, a mid-cascade discovery
  read a stale `false` and `_closePositionFully` WIPED the position's collateral accounting — orphaning
  a clone that still physically held the funds and leaving the lot permanently unauctionable.
  → The re-read only ever promotes `false -> true`. Do not "optimize" it away.

- **A blacklist auction may open on a lot worth ZERO, and that auction can never be settled.** Looks
  like a pointless auction and a contradiction. It is the only write-off path for two real states —
  a balance the issuer DESTROYED outright (Tether `destroyBlackFunds`) and a POOLED sub-floor position
  that owns no clone. `routeFrozenToBadDebt` is `onlyAuction` and `concludeUnsoldBlacklistAuction`
  requires an EXISTING auction, so rejecting the zero-value start (the pre-2026-08-27 behaviour)
  severed the last exit and left residual debt with NO write-off path at all. The window exists purely
  to expire into the bad-debt cascade; `settleBlacklistAuction` refusing a zero-face lot is what keeps
  it from becoming a free-clone giveaway. Source: owner ruling 2026-08-27.
  **Widened, not changed in kind, by the frozen-only lot (2026-09-19):** because the quote now prices
  only the FROZEN entries, a position whose frozen denom was DESTROYED can quote 0 even while it still
  holds valuable HEALTHY custodied entries — a state the whole-clone quote would have priced above
  zero. The auction opens, can never settle, and expires; `routeFrozenToBadDebt` then correctly
  REVERTS `FrozenRoutingRequiresAllFrozen`, because those healthy entries are live seizable collateral
  and belong in ordinary liquidation rather than being written off into the cascade. → Do not file
  "zero-face auction leaves the position stranded" for a position that still holds seizable
  collateral; liquidation is its path, not the waterfall.

- **Sub-floor (below `CUSTODY_VALUE_FLOOR`, $5) positions stay POOLED and may be frozen and auctioned
  like any other.** Looks like an unprotected class of user. Owner ruling 2026-08-27: "The minimum is
  a spam detector which means handling it adversarially isn't bad, we can freeze AND Auction, these
  will never be real users." → Do not file findings that sub-floor pooled positions receive weaker
  freeze handling than custodied ones. **NARROWED 2026-09-19 (see the no-pooled-holder-fallback entry
  above):** such a position's DETECTION route is now `observedFrozen` from a real engine-gated seizure
  failure only — `probeFrozen` refuses it (`NoProbeHolder`) and `_isFrozenFor` does not probe the pool
  on its behalf. The 2026-08-27 stance is unchanged in substance (a sub-floor position that IS frozen
  is still freezable and auctionable); what was removed is a SHARED, pool-address verdict being
  written onto individual positions.

- **`Cdp.probeFrozen` is PERMISSIONLESS and writes state.** Looks like an unguarded write to the flag
  that gates a 99%-off Dutch auction. It is guarded, but by CONSTRUCTION rather than by an access
  check — see `specs/CAPITAL_LOSS_SURFACE.md` row CU-4 for the full stack. The short version: the
  probe has no recipient argument to abuse, enforces the 400k gas floor before AND after so an OOG
  cannot be read as a freeze, requires a non-zero balance and moves 1 wei to ITSELF so it cannot
  false-positive on an honest token, and fails toward "not frozen" in every ambiguous case. It is also
  symmetric — a successful probe CLEARS a stale flag. → Before filing a finding here, read the
  adversarial tests E4-E8 in `test/UsdcBlacklistAuction.t.sol`; they already encode the griefer.

- **`LiquidationEngine`'s `if (anyAssetFrozen) revert AssetFrozen();` is the ORACLE CIRCUIT-BREAKER,
  not a blacklist guard.** `anyAssetFrozen` is set from `!_isPriceSafeView` — a stale/degraded price
  feed — and has nothing to do with issuer blacklists. The name collides with the custody subsystem's
  vocabulary and reads as a blacklist hard-stop. → Flagged as misleading, not as a defect.

## Custody value floor + clone recycling (PORT-ONLY; owner ruling 2026-08-27, grafted from `feat/custody-phase-b`)

- **Sub-floor positions deliberately do NOT get a custody clone.** A position is promoted into its
  own `PositionCustody` clone only once its collateral crosses `CUSTODY_VALUE_FLOOR`
  (`contracts/lib/DeploymentDefaults.sol`, $5); below it the collateral sits in the shared CDP pool.
  Looks like an isolation gap. It is the deliberate spam-tier boundary — see the owner ruling in the
  section above ("the minimum is a spam detector … these will never be real users"). → Do not file
  "sub-floor positions are not isolated" as a finding. **The 2026-09-18 default-on ruling did not
  change the floor, and deliberately so** ("sub-floor positions are spam-tier" is a standing,
  separate ruling) — but it does make the floor MORE load-bearing: with every wired denom custodied,
  the floor is now the only bound on an unreclaimable (EIP-6780) clone population across the whole
  collateral set, where before it bounded only the registered denoms. → Treat the floor as a
  launch-critical parameter, not a nicety; do not file "the floor should also have been inverted".

- **Custody is evaluated ONLY at action time** (deposit / withdraw / close / the explicit
  `ensureUsdcCustody` trigger), never on price drift. A position that crosses the floor purely because
  the oracle moved does NOT promote or demote until it is next touched. Looks like a missed update; it
  is what keeps custody movement out of the price path, where it would be both unbounded-gas and
  front-runnable.

- **No hysteresis band** — promote and demote compare against the SAME threshold. Looks like a
  flap-inducing oversight. Bounded in practice by the action-time rule above: flapping costs the
  flapper a deposit/withdraw each time.

- **Demotion is SKIPPED when the clone is frozen.** A frozen clone cannot be swept back into the pool
  (that is the whole point of the freeze), so a sub-floor frozen position keeps its clone and is left
  to the blacklist-auction path instead. Looks like the floor failing to apply; it is the freeze
  taking precedence over the economics.

- **`_reconcileCustody` BAILS OUT ENTIRELY on unavailable or unsafe valuation.** This includes
  an unset oracle, a configured feed's price/safety read reverting, or any collateral component
  reporting unsafe. `_resolvePricesView` remains tolerant for rate callers, but custody now reads
  complete safe prices independently; otherwise an unavailable feed's zero fallback could sweep
  an isolated position back into the pool. Fresh integration review reproduced that failure after
  the 2026-09-08 explicit-floor change; instance/class regressions in `CustodyFloorRecycling.t.sol`
  now preserve clone, balances and recycler through outages and allow demotion once a valid
  below-floor quote returns. Refusing to move custody without valid price data preserves isolation.

- **Drained clones are RECYCLED, never destroyed.** EIP-6780 (Cancun) makes `SELFDESTRUCT` unable to
  erase the code or storage of a contract created in an earlier transaction, so a closed position's
  clone can never be reclaimed by destruction. `Collateral`'s free-list re-issues it. The candidate
  loop deliberately SKIPS a failing candidate rather than reverting — a poisoned entry must never be
  able to block clone acquisition for everyone.

- **The free-list scan is BOUNDED at `MAX_FREE_LIST_SCAN` = 5 candidates per `acquireClone`, and the
  bounded scan still POPS what it inspects** (`contracts/Collateral.sol:140`, loop `:543`; added
  2026-09-19). Looks like an arbitrary magic number, and like a recycler that gives up too early — a
  fresh clone is minted while recyclable entries still sit on the list. It is a DoS bound. Skipping a
  bad candidate handles ONE poisoned entry; it does nothing about MANY. Each candidate costs three
  external staticcalls (`detached()`, `cdp()`, `isEmpty()`) and `isEmpty()` walks that clone's
  `_tokens` list, so an unbounded scan let anyone who can get clones released (closing or demoting
  their OWN positions — permissionless by design) and then donate 1 wei to each build a prefix that
  is never acceptable: `isEmpty()` reads live `balanceOf`, `_tokens` is never pruned, and nobody can
  move the dust back out because the released clone is bound to no position. A long enough prefix ran
  `acquireClone` out of gas; the revert rolled the `pop()`s back with it, making the prefix PERMANENT
  and bricking every promote — every deposit into a position above `CUSTODY_VALUE_FLOOR`. → Do not
  file "the recycler mints while the free-list is non-empty" as a finding, and do not "improve" the
  scan by removing the cap or by skipping candidates without popping them.
  - **OURS, not inherited.** Before the 2026-09-18 default-on ruling nothing was custodied unless an
    owner registered the denom, so on the shipped configuration no clone was ever minted or released
    and `_custodyFreeList` was provably always empty — the unbounded loop had no reachable input.
    Default-on makes released clones ordinary, which is what makes a poisoned free-list reachable, so
    the bound belongs to that change rather than being a pre-existing defect we inherited.
  - **SELF-DRAINING is why it is a rent and not a brick.** Popping every inspected candidate consumes
    a poisoned prefix 5 entries per acquisition instead of stepping over it, so the attacker must
    fund and poison 5 fresh promote/demote cycles to tax ONE victim promote by ~95k gas, and a
    recyclable clone deeper in the list is reached after `ceil(prefix / 5)` acquisitions.
  - **The cap is deliberately not 0 or 1** — recycling has to survive it. EIP-6780 makes a clone
    un-reclaimable, so a dead recycler would ratchet the clone population with CUMULATIVE rather than
    concurrent positions. Both sides are pinned:
    `test_Custody_FreeListScanIsBounded_PoisonedHeadCannotBrickPromote`,
    `test_Custody_PoisonedPrefixSelfDrains_DeepCloneEventuallyReached` and
    `test_Custody_ScanCap_StillRecyclesHeadClone` (`test/CustodyFloorRecycling.t.sol`).

- **Two sources of truth for the clone implementation, on purpose.** `Cdp.usdcCustodyImpl` (setter,
  authoritative) and `Collateral.custodyImpl` (recycler). The CDP mints locally when `Collateral` is
  unwired and routes through the recycler when it is wired. The hazard is real and is converted into a
  DEPLOY-TIME gate: `_assertConformance` pins `collateral.custodyImpl() == cdp.usdcCustodyImpl()`.
  → Do not "simplify" by deleting one without moving that require.

- **`closePosition` pays an isolated position from its CLONE, not the pool** (fixed 2026-08-27).
  Recorded because the ASYMMETRY is what looks wrong: `withdraw` and `closePosition` both branch on
  `isCustodiedDenom` now, and they must stay in lockstep. Before the fix `closePosition` sent
  unconditionally from the pooled balance, which either reverted or paid the closer out of OTHER
  USERS' pooled funds. It was invisible because custody used to require an explicit opt-in; the
  automatic $5 promotion is what made it default-reachable. Regression:
  `test_Custody_ClosePosition_PaysFromCloneNotSharedPool`.
## Autonomous adapter-wiring (PORT-ONLY; added 2026-08-23)

The end-to-end autonomous-onboarding self-wire — the oracle-adapter stack
(`contracts/oracle/Adapter4626Base.sol`, `Erc4626UnwrapAdapter.sol`,
`OracleTemplateFactory.sol` + interfaces `IOracleTemplateFactory`/`IOracleView`/`IERC4626Rate`),
the `Oracle.setOracleFactory`/`setAdapterSource` gate, the STEP BA-7 three-organ self-wire in
`LtvDisco._bootstrapAsset`, and the three identity setters (`LtvDisco.setLiqQueueContract`,
`LiqQueue.setLtvDiscoContract`, `LiquidationEngine.setLtvDiscoContract`) — has **no Rust /
CosmWasm analogue** (`membrane-core` onboarding is governance-driven). Design memo of record,
rulings R1–R5: `docs/AUTONOMOUS-ADAPTER-WIRING-DESIGN.md` (2026-08-23). Parity audits MUST NOT flag
any of it as drift. `.qnt` specs are intentionally NOT extended for it (PORT-ONLY). Entries below in
the *what looks wrong → why intentional → source* shape.

- **Adapter WIRING is owner-launch-gated while factory MINTING is permissionless — the two look
  inconsistent, and `deployErc4626Unwrap` accepts caller-supplied clamp params.** → By design (memo
  R1). `OracleTemplateFactory.deployErc4626Unwrap` is permissionless and takes DATA-only params (the
  factory injects the canonical `oracle`), but `Oracle.setAdapterSource`/`setOracleFactory` are
  `onlyOwner` and die at renounce. The caller-supplied `maxYieldPerSecondWad` /
  `redeemDivergenceToleranceWad` are owner-REVIEWED at *wire* time precisely because wiring is
  owner-gated — which RECONCILES the apparent tension with `DISCO-FAMILY-KEYING-DESIGN.md` DFK-17
  ("clamp params must be template-fixed before ANY autonomous wiring ships"): DFK-17 binds the FUTURE
  permissionless `setAdapterSource` shipping with the family-keying workstream, NOT this launch-gated
  build. `AOR-OQ-1..5` in `AUTONOMOUS-ORACLE-RISK-REGISTER.md` stay open against that future work, not
  this. A wired adapter is authoritative + fail-closed (memo R2 — GP-0.5/IPS-0.5, no fallthrough). Do
  NOT flag the mint/wire asymmetry, the caller-supplied clamp params, or the fail-closed no-fallback as
  bugs. → Source: memo R1/R2; DFK-17.
- **`Cdp.setAssetToken` and `LiquidationEngine.setCollateralToken` lost their overwrite-ability and now
  revert on a second write (`AssetTokenAlreadyWired` / `CollateralTokenAlreadyWired`), and both gained
  a non-owner (`ltvDisco`) caller.** → By design (memo R3). For an autonomous asset `denom ==
  bytes32(uint160(token))`, so the denom IS the token — first-wire-wins is safe and re-wire is
  meaningless. Auth becomes *owner OR the wired LtvDisco identity* (granted by the three owner launch
  setters, which die at renounce — consistent with the settled renounce-freezes-config model).
  `DeployFullSystem.s.sol` wires each denom exactly once, so genesis is unaffected. Do NOT flag the
  removed overwrite path or the disco caller as a regression / missing-Rust. → Source: memo R3;
  `specs/AUTONOMOUS_COLLATERAL.md` §12.
- **`_bootstrapAsset`'s atomic oracle push (Bug09 fix) only reverts `BootstrapOracleRouteFailed` when
  `v3Factory != address(0)` — a `v3Factory == 0` bootstrap can still onboard with no oracle route,
  which looks like the Bug09 half-onboard surviving.** → By design (memo R4, deviation accepted
  2026-08-23). Voting-based deployments deliberately run `v3Factory == 0` and supply routes
  out-of-band via route voting (`_syncRouteToOracle` graceful path — see `test/Stream1/RouteVoting.t.sol`);
  gating the revert on route *enumeration being active* fixes the silent half-onboard exactly where it
  could occur while keeping the two-phase voting workflow alive. The bug class ("cross-organ call in a
  swallow-all `catch {}` half-completing a state transition") is mechanically gated by
  `scripts/check-swallowed-catch.sh` (CI step `Swallowed-catch gate`); its
  `scripts/swallowed-catch-allowlist.txt` names the reviewed-intentional swallow sites — do NOT flag
  an allowlisted `catch {}` as the Bug09 class, and do NOT flag the `v3Factory == 0` permissive path
  as a residual half-onboard. → Source: memo R4; `test/regression/Bug09.t.sol` (RED-on-old-code
  evidence in its header); `specs/AUTONOMOUS_COLLATERAL.md` §12.2.

- **OWNER RULING 2026-08-25 (SUPERSEDING) — oracle adapter TEMPLATES stay EVOLVABLE; the resting
  state is VOTE-GATED, not FROZEN.** Owner ask, verbatim: *"allow me the owner and MBRN voting from
  the Disco to add new oracle adapter templates so that we can continue evolving. To clarify, I the
  owner dont need a vote."* Two legs: (i) pre-renounce the OWNER registers/points templates
  directly, no vote — **unchanged from today**; (ii) MBRN voting off the LtvDisco stake becomes the
  durable **post-renounce** path. This SUPERSEDES the design recorded above and in
  `AUTONOMOUS-ORACLE-RISK-REGISTER.md` AOR-1/AOR-OQ-6 that the template set is **permanently** sealed
  by the one-way `freezeRegistration()` latch with "deploy a new factory + re-point
  `Oracle.oracleFactory`" as the only escape, and it NARROWS the 2026-08-16 autonomy ruling
  ("nothing owner-gated outside launch") — an MBRN-staked vote is not a standing admin power, so
  vote-gated is now an ALLOWED resting state where previously only frozen was.
  **⚠ SCOPE — this is a dated design ruling, NOT shipped code. `TemplateVote` does not exist**
  (memo only; no `TemplateVote.sol`). Until it ships, every behaviour described above and in
  `specs/verbose/04-infrastructure.md` / the `OracleTemplateFactory` NatSpec is **LIVE CURRENT
  BEHAVIOUR**: the freeze latch really is permanent in the deployed code, and there is no vote path.
  Do NOT read this bullet as "the latch is gone." Three follow-on rulings, same day: **TV-R1** vote
  weight = the LtvDisco capital-at-risk accumulator (MBRN staked behind live assets and slashable;
  idle wallet MBRN carries ZERO weight; exiting stake drops at `requestUnstake`); **TV-R2** that
  weight is block-number CHECKPOINTED and snapshotted at proposal creation (stake acquired after a
  proposal is posted has zero weight); **TV-R3** the whole stack is a **LAUNCH BLOCKER** — it needs
  LtvDisco and Oracle code changes that cannot be installed after `renounceOwnership()`, so "add it
  later" is false. Note the immutability correction that makes the ruling actionable:
  `registerTemplate` alone can NEVER add new code to an immutable factory — the real lever is making
  `Oracle.setOracleFactory` (and `setAdapterSource`) vote-executable. → Source: dated owner ruling
  2026-08-25; **canonical memo `docs/TEMPLATE-VOTE-DESIGN.md`** (TV-R1/TV-R2/TV-R3 in §7, build
  order §8); amended in `docs/AUTONOMOUS-ADAPTER-WIRING-DESIGN.md` (banner + R1),
  `docs/AUTONOMOUS-ORACLE-RISK-REGISTER.md` (AOR-1 / summary row / AOR-OQ-6),
  `specs/AUTONOMOUS_COLLATERAL.md` §12.3.
- **SUPERSEDED IN INTENT (2026-08-16 → 2026-08-25) — "the template set is sealed FOREVER by
  `freezeRegistration()`; a new template family is a factory redeploy."** Recorded for provenance,
  and STILL DESCRIPTIVE OF THE DEPLOYED CODE — the latch, its one-way semantics, and the
  new-factory-plus-re-point escape hatch are all real today and must not be flagged as bugs. What is
  superseded is the *intent* that this be the permanent resting state (AOR-OQ-6's "RESOLVED —
  shape 2, sealed"). The finding behind it stays cited and stays load-bearing: a lister must never be
  able to register template *code*, only instantiate templates with params, which is why the vote
  payload in `TEMPLATE-VOTE-DESIGN.md` §5 is deliberately narrow (`registerTemplate` /
  `setAdapterSource` / `setOracleFactory` only, never an arbitrary batch). → Source: 2026-08-16
  autonomy ruling (shape 2), narrowed by the 2026-08-25 ruling above.

## Expiry-series oracle adapter (PORT-ONLY; added 2026-08-25)

The PT / expiry-series price-source surface — `contracts/oracle/ExpirySeriesAdapter.sol`, the four
minimal vendor interfaces in `contracts/interfaces/pendle/`
(`IPMarketMinimal`/`IPPYLpOracle`/`IPPrincipalTokenMinimal`/`IPYieldContractFactoryMinimal`), and the
`OracleTemplateFactory.deployExpirySeries` / `setSeriesBandConfig` pair — has **no Rust / CosmWasm
counterpart**: `membrane-core` prices no principal tokens at all and has no expiry-aware source type.
Parity audits MUST NOT flag any of it as drift, and `.qnt` specs are intentionally NOT extended for
it (PORT-ONLY). Design record of record, rulings ESA-R1–R7: `docs/EXPIRY-SERIES-ADAPTER-DESIGN.md`
(2026-08-25); pre-code loss rows `specs/CAPITAL_LOSS_SURFACE.md` §ESA (ESA-A1/ESA-A2). Entries below
in the *what looks wrong → why intentional → source* shape.

- **A rate outside the discount band makes the asset UNPRICEABLE — the adapter returns `(0, false)`
  and both borrows AND liquidations halt, instead of serving a clamped price that would at least let
  liquidators clear.** → By design (ESA-R2). Fail-closed is deliberate: an out-of-band rate makes the
  asset unpriceable rather than mispriced. The cross-check's suggested split ("serve the clamped
  price to liquidations, block only new borrows") is NOT EXPRESSIBLE — for adapter-sourced assets
  `Oracle.isPriceSafe` IS the adapter's `ok` bool and `Oracle.getPrice` reverts on `ok == false` with
  no fallthrough (STEP GP-0.5 / IPS-0.5, memo R2). Serving a silently clamped price was rejected
  because at the band FLOOR it accepts overvalued PT for NEW debt during a genuine rate dislocation —
  the bad-debt path — and a floored price would not clear liquidations anyway (floor > market ⇒
  liquidator loss). This matches the existing `Adapter4626Base` realizability idiom and Cdp's
  per-asset frozen-price handling (`_isPriceSafeView` → `anyAssetFrozen`). Do NOT flag the halt-both
  behaviour, the absence of a liquidation-only clamp, or the missing fallback as a bug. → Source:
  ESA-R2; `docs/EXPIRY-SERIES-ADAPTER-DESIGN.md`.
- **The Pendle yield-contract-factory allowlist and the pinned `PendlePYLpOracle` address are
  hardcoded constants in the template, which looks like exactly the kind of curated data that
  DFK-17 says must live in a registry.** → By design (ESA-R4, R9-am applied). The trust tiering is
  explicit and the two tiers are NOT interchangeable: the factory allowlist (mainnet addresses,
  legacy + V3–V6, verified against `pendle-core-v2-public` `deployments/1-core.json` 2026-08-25) and
  the deterministic cross-chain `PendlePYLpOracle` are **template-fixed CODE** — machinery identity,
  changed only by shipping a new template. Only the per-SY band config
  (`{underlyingDenom, twapDuration, baselineRatePerSecWad, maxImpliedRatePerSecWad}`) is **curated
  DATA** (owner pre-freeze now, curated-metadata registry post-launch). A permissionless deployer
  supplies ONLY the market address — safety params are never caller-supplied (DFK-17; ESA-A1), which
  is the *opposite* of the `deployErc4626Unwrap` shape and is why this template is safe to expose
  more widely than that one. Do NOT flag the hardcoded address sets as un-curated config or as a
  DFK-17 violation. → Source: ESA-R4; DFK-17; `specs/CAPITAL_LOSS_SURFACE.md` ESA-A1.
- **SY identity is not verified on-chain — the adapter trusts the curated `sy` binding rather than
  asking Pendle whether the SY is genuine, which reads like a missing validity check.** → By design,
  and it is a design CONSEQUENCE, not an omission: **no on-chain `isValidSY` registry exists**
  (verified 2026-08-25 — a `syFactory` is deployed but exposes no validity view). There is nothing to
  call. SY identity therefore rides the curated binding (ESA-A2, R7), where it is disciplined
  economically: the binding is proposer-staked through the member's own pool and locked through the
  onboarding window. What the adapter CAN check, it does, in template-fixed code — `isMember` uses
  raw staticcalls with explicit `returndata.length == 32` gates (typed try/catch does NOT catch decode
  failures from a malicious fallback) to require `token.SY() == boundSy` ∧ `token.factory() ∈
  allowlist` ∧ `factory.isPT(token)` (ESA-R5, R10(iii)). Do NOT flag the absent SY-registry check as a
  missing gate. → Source: ESA-R4/ESA-R5; `specs/CAPITAL_LOSS_SURFACE.md` ESA-A2.
- **`deployExpirySeries` self-checks the market's resolved PT but a FAKE market naming a REAL PT
  still deploys, with attacker-controlled `observe`/`readState` — an acknowledged residual, not an
  oversight.** → By design and RECORDED (ESA-R7). The deploy-time gate runs the fresh adapter's own
  `isMember` on the market's resolved PT (allowlist-minted ∧ `isPT` ∧ redeems into the band-config
  SY) and reverts `MachineryCheckFailed` otherwise, so a fake market naming a FAKE PT cannot mint an
  adapter. The residual is bounded — the band still constrains the price — and contained today by the
  fact that `Oracle.setAdapterSource` wiring is owner-reviewed (AAW-A2 WIN). **OBLIGATION carried
  forward:** before wiring ever becomes permissionless (family workstream, and note the 2026-08-25
  ruling above makes `setAdapterSource` vote-executable), the deploy or wire path MUST add a
  market-validity gate (`marketFactory.isValidMarket`) — and the Pendle market-factory series is
  versioned (V7 exists), so the address set must be re-verified at that time. Related: the adapter
  constructor is public, but only factory-minted adapters reach `isAdapter`, and the binding registry
  must likewise consult only factory-minted adapters (registry-side obligation). Do NOT flag the
  fake-market residual as an unknown finding — flag it only if the permissionless-wiring gate ships
  WITHOUT the `isValidMarket` check. → Source: ESA-R7; `docs/EXPIRY-SERIES-ADAPTER-DESIGN.md`;
  `specs/CAPITAL_LOSS_SURFACE.md` §ESA.

## LTV-cap listings — no delay above the 90% default, no mixed-class positions (PORT-ONLY; owner ruling 2026-09-17, cap model 2026-09-19)

**Owner ruling, verbatim (2026-09-17):** *"We should remove delays from stablecoin positions …
remove the ability to add stablecoins to positions that have volatile assets so we can accurately
skip the delay. Collateral will need to be labeled a stablecoin upon asset creation."* Supersedes,
FOR STABLECOINS ONLY, the 2026-09-11 ruling that every asset carries `max_threshold_to_delay = 4e16`.

**Owner ruling, verbatim (2026-09-19, supersedes the boolean label mechanism below):** *"make
max_ltv_cap the parameter and drop the label & just make a UI note in our curator notes on the
Board that setting this cap enables or disables delays."* On evolving an asset's risk parameter:
list a NEW segment (same token, new cap) rather than changing the cap under open positions.

- **What looks wrong:** `Collateral.AssetParams` grows a `uint256 max_ltv_cap` field
  (`Collateral.sol:75`, trailing field, its own storage slot — replaced a `bool is_stablecoin`)
  that no Rust `cAsset` (`membrane-core/packages/membrane/src/types.rs:432`) carries;
  `Collateral._registerAsset`/`updateAsset` force `max_threshold_to_delay == 0` whenever the cap is
  above the default (`_noDelay`/`_requireNoWindowIfNoDelay`, `Collateral.sol:344-351`);
  `Collateral.currentMaxLTV` clamps the Disco-voted LTV to the ASSET's own cap instead of a single
  global ceiling (`Collateral.sol:445-451`); `Cdp.deposit`'s single `collateral_assets.push` site
  (`Cdp.sol:1454-1481`) gained a new external call, `collateral.requireSameCollateralClass(...)`
  (`Cdp.sol:1471`), that can revert a deposit for a reason with no Rust counterpart
  (`MixedDelayClassCollateral`); and `LiquidationEngine._step2_collateralAssess` folds a zero
  `avgMaxThresholdToDelay` into the existing instant-mode flag
  (`p.instantMode = _instantMode[key] || (address(v) != address(0) && p.avgMaxThresholdToDelay == 0)`,
  `LiquidationEngine.sol:1358` — this line and its logic are UNCHANGED by the 2026-09-19 edit),
  so a position nobody ever called `setInstantLiquidationMode` on can still liquidate with **no
  delay window and no timer**. A parity or security auditor's first read of any of these pieces in
  isolation is "undocumented divergence" or "missing precondition."
- **Why it's intentional:** this is the SCI (stable/no-delay-collateral isolation) design, ruled
  2026-09-17, pre-code-recorded at `specs/CAPITAL_LOSS_SURFACE.md` §SCI (SCI-A1/SCI-A2/SCI-A3)
  before implementation, and RE-RULED 2026-09-19 to make the immutable per-asset LTV cap — not a
  boolean label — the listing's single risk parameter, with the delay-window class and the
  position's collateral CLASS both DERIVED from it. Rationale (owner's arithmetic, unchanged by the
  09-19 edit): the 96% no-delay ceiling (`NO_DELAY_LTV_HARD_CAP`, `Constants.sol:32`) is ABOVE the
  code-immutable default cap `MAX_LTV_HARD_CAP` = 90% (`Constants.sol:23`, now the delayed-class
  boundary rather than an absolute ceiling) — at a 90% cap the 4%/8h window gives only
  0.90 × 1.04 = 93.6% immediate threshold, but at a 96% cap the SAME window puts the
  immediate-liquidation threshold at 0.96 × 1.04 = 99.84% LTV — a 0.16% keeper buffer — and a depeg
  gives no time to wait for the window to expire; the delay exists to let a position recover from a
  price wobble, and a listing whose cap is set that high either holds its value or it doesn't. The
  pieces are one mechanism, not independent changes: (1) the cap is set ONLY on owner-gated
  creation paths (constructor genesis list `Collateral.sol:191-199`, `addAssetAtInstantiate`
  `Collateral.sol:208-212`) and is IMMUTABLE afterwards (`updateAsset` reverts `LtvCapImmutable`,
  `Collateral.sol:312-313`; passing `0` means "leave unchanged") — no open position's liquidation
  regime ever changes underneath it; the Disco-only autonomous `maybeOnboard` path hard-codes
  `max_ltv_cap = 0` (`Collateral.sol:281-288`), i.e. the 90% default/delayed class, because it has
  no owner/governance step — the owner's intended labeller for an autonomous listing's cap is an
  LTVDisco vote at bootstrap (2026-09-19: *"it has to be an LTVDisco vote on bootstrap … if they
  mess up the liquidation labeling it's on them"*), which is a FOLLOW-UP, **not built**; (2) the
  zero window is enforced structurally, not just at register (`_requireNoWindowIfNoDelay` re-runs
  on every `updateAsset`), so stored state can never contradict the derived class; (3) isolation
  (`Cdp.sol:1471`) makes the zero window EXACT rather than a value-weighted blend — without it,
  seeding a high-LTV no-delay position with a sliver of delayed collateral would buy back the exact
  thin-buffer delay the ruling removes, and there is exactly one `push` site so the check covers
  every position by induction over immutable caps (cap immutability + single-entry-point is what
  makes the induction argument sound, not an assumption); (4) the zero-window derivation in
  `LiquidationEngine` deliberately RIDES the existing PORT-ONLY instant-mode branch
  (rulings 2026-08-12..14) instead of adding a new one — same threshold formula
  (`threshold = avgMaxLtv`), same fee reference (`_step9_feeTransfer`'s `refLtv = avgMaxLtv`), same
  solvent-side revert (`InstantModeNotLiquidatable`) — so **a no-delay-only position has no
  liquidation delay** is not a new liquidation code path, just a new way to reach the existing
  instant-mode path (covered by `test_LE_InstantMode_*` in `test/LiquidationEngine.t.sol` and, for
  the zero-window entry, by `test/StableCollateralIsolation.t.sol`).
- **Segments — how a listing evolves (owner-ruled 2026-09-19):** the cap is immutable per denom, so
  an asset that needs a different cap is NOT updated in place — a NEW segment (same underlying
  token, a new denom, the new cap) is listed, and the OLD segment's supply cap is zeroed so it stops
  accepting new deposits; open positions keep the cap/class they were created under. **Unresolved
  coordination:** this segment model (one token → potentially several denoms, one per distinct cap)
  CONFLICTS with the in-flight branch `fix/asset-token-denom-injectivity`, whose direction is one
  denom per token. Not reconciled as part of this change; the register should read the intended
  invariant as "one denom per (token, cap)" until the two branches are coordinated.
  Owner 2026-09-19, same day: segments do NOT share Disco backing, lender tranches or LiqQueue
  depth — "it's different-parameter'd borrow risk, so it shouldn't really be shared" — so each
  (token, cap) segment is a fully separate market on every denom-keyed axis, by design.
- **Dust class-pinning — owner-ruled NOT protected against (2026-09-17):** *"Dust-depositing
  seems unnecessary to protect against since any real position is started by adding collateral,
  so a user will always have control over which type of position they are setting."*
  `requireSameCollateralClass` only has something to compare against once a position holds ≥1
  entry, and `Cdp.deposit` is permissionless per position, so a third party CAN pin the class of
  an EMPTY pre-existing position (one the owner fully withdrew, or one a liquidation emptied)
  with a dust deposit. A NEW position is created by the owner's own first deposit
  (`deposit(0, …)`, atomic), so its class is always the owner's choice. Effect of the pin: the
  owner's next cross-class deposit into that old position reverts
  `MixedDelayClassCollateral`; no funds move and nothing becomes liquidatable. Recovery: open
  a fresh position (or withdraw the dust). Do not re-flag without a capital-loss path.
- **Recall-only lane (owner-ruled 2026-09-17, BOTH delay regimes):** `_step1_5_venueRecall`
  mutates CDP/Debt state BEFORE `_step2_collateralAssess` classifies. When this call's recall
  CURES the position (`totalRepaid > 0` and post-recall `currentLtv <= avgMaxLtv`) master
  mishandled it both ways — instant lane: `TimerStarted` ⇒ `revert InstantModeNotLiquidatable` ⇒
  the completed recall rolled back, identically on every retry; delayed lane: the recall committed
  but the keeper was paid nothing and a delay timer was armed on a now-HEALTHY position. Rulings:
  the recall COMMITS; *"the Keeper needs to get paid anytime CDP.liquidate is called by them"*;
  *"we shouldn't arm the timer of a healthy position"*. Now (STEP 2.5, before SavedByDelay) the
  engine sets `recallOnly`: the ordinary `_step9_feeTransfer` runs with `repayTarget = totalRepaid`,
  `currentLtv` = the PRE-recall LTV, and fee reference = max LTV in both modes (a recall is never
  delayed by the window); Steps 3–5 (collateral cascade) are skipped; a stale timer is CLEARED,
  never armed; a normal settleable result is stashed (`debtRepaid` = the recall, so the CDP's
  `rRepaid − _recalledDebtThisLiq` netting retires nothing twice); NO Disco
  `lastLiquidationTimestampForAsset` stamp. Unchanged by design: a recall that leaves a delayed
  position IN-BAND still arms the timer (timer-arming keeper pay is a separate gas-lane item —
  owner: batch-arm off oracle prices); SavedByDelay with no recall stays unpaid (owner: "isn't
  curing at risk assets so no pay"). A keeper is NEVER paid on a position that was solvent when they
  called: the lane reverts `PositionNotLiquidatable` when the PRE-recall LTV is <= max LTV (which
  also rolls the recall back — correct for a healthy position). The former residual (fee debit
  tipping a just-cured position over the line ⇒ whole call reverted) is CLOSED: `Cdp.liquidate`'s
  post-check is now "LTV must not increase" (owner-ruled 2026-09-17), not full solvency. This lane
  is UNCHANGED by the 2026-09-19 cap-model edit.
- **Disposition (owner-ruled 2026-09-17, cap model 2026-09-19):** intended PORT-ONLY (rule N4).
  Parity audits MUST NOT flag `max_ltv_cap`, `requireSameCollateralClass`/`MixedDelayClassCollateral`,
  or the `avgMaxThresholdToDelay == 0` instant-mode derivation as drift from `membrane-core` — there
  is nothing to be in parity with. A no-delay-only position having no liquidation delay is BY DESIGN
  per the ruling; do not re-flag it without new evidence of an actual capital-loss path. The dust
  class-pinning residual above is likewise owner-ruled (2026-09-17).
  **Launch set (owner-ruled 2026-09-17, "label all three launch assets as stablecoins"; cap values
  owner-ruled 2026-09-19):** `script/DeployFullSystem.s.sol` ships `SUSDS_LTV_CAP` /
  `SYRUPUSDC_LTV_CAP` / `SCRVUSD_LTV_CAP` all `96e16` (`script/DeployFullSystem.s.sol:269-271`) —
  yield-bearing dollars list at the no-delay cap, so NO launch asset has the 4%/8h window and none
  can share a position with WETH, which lists at `WETH_LTV_CAP = 90e16` (`:272`, delayed class /
  default). Do not flag the missing window on the three yield-dollar assets as a regression of the
  2026-09-11 "every asset 4e16" ruling.
- **Citations / spec:** `contracts/Collateral.sol` (grep `max_ltv_cap`, `SCI-A1`);
  `contracts/Cdp.sol` (grep `SCI-A2`); `contracts/LiquidationEngine.sol` (grep `SCI-A3`);
  `contracts/lens/FrontendLens.sol` (`ICollateralViews.assets` 7-tuple trailing `uint256
  max_ltv_cap`, new `noDelay(bytes32)`; `CollateralParams.maxLtvCap`/`.noDelay`,
  `FrontendLens.sol:222-223`); `script/DeployFullSystem.s.sol` `_onboardLaunchAsset`
  (`:1025-1049`), `_assertLtvCap` (`:1054-1064`); `test/StableCollateralIsolation.t.sol`;
  `specs/CAPITAL_LOSS_SURFACE.md` §SCI; SPEC_MAP rows `COL.port.inv_ltv_cap_immutable`,
  `COL.port.inv_no_delay_iff_cap_above_default`, `COL.port.inv_autonomous_default_cap`,
  `COL.port.inv_current_max_ltv_clamped_to_asset_cap`,
  `CDPP.port.inv_position_single_collateral_class`, `LEP.port.inv_zero_window_is_instant_mode`;
  verbose specs `04-infrastructure.md` §3.2/§3.3/§3.4/§3.5/§3.5b, `01-credit-core.md` §2.A.1, §1.3
  (`_instantMode`), §6 Step 2.

## `LiquidationEngine.liquidate` is Cdp-only — split contracts inherit the original's authorization (PORT-ONLY; owner ruling 2026-09-17, change-control N12)

Owner, verbatim: *"Anytime a contract is split up, we need to only allow the previous contract
authorization to use it, therefore, CDP should be the only contract that can call engine.liquidate,
there is no reason for that to be a permissionless call."*

- **`engine.liquidate(positionId, owner, caller)` reverts `NotCdp()` for every caller except the wired
  `positionView` (the Cdp), and fails closed while unwired. Keepers cannot call the engine.** → By
  design. The keeper entrypoint is `Cdp.liquidate`, which carries the solvency / grace / price-safety
  preconditions and forwards the real keeper as `caller` (fee recipient). Rust has no analogue because
  the liquidation steps are reply handlers INSIDE the CDP contract (`liquidations.rs:128-130` is the
  gate in front of them); the caller gate is what restores that privacy on a separate address. Do NOT
  flag the engine entry as "should be permissionless for keepers", and do NOT flag the missing 2-arg
  `liquidate(positionId, owner)` as interface drift — it was deleted with the gate (once Cdp-only it
  could only route the keeper fee to the Cdp; Parity Min-2). → Source: owner ruling 2026-09-17;
  `specs/verbose/01-credit-core.md` §2.C.1; regression `test/regression/N12EngineCallerGate.t.sol`.
- **Unit tests prank as the mock `positionView` to drive the engine.** → By design (N12 moment 3): the
  wired view IS the Cdp stand-in. A test that drives the engine from a keeper address is pinning the
  defect; `test_N12_*` holds the arbitrary-caller-reverts assertions.
- **`setInstantLiquidationMode` and `clearRecoveredTimer` stay permissionless.** → By design,
  registered in `scripts/unguarded-mutators.json` with their preconditions. `clearRecoveredTimer`'s
  un-accrued-debt residual (≤ interest over the episode, borrower-favourable) is recorded as SCA-L3 in
  `docs/SPLIT-CONTRACT-AUTHORIZATION-SWEEP-2026-09-17.md` — flag it only if it grows a value path.
- **Every OTHER unguarded state-mutating external on a deployed contract is classified in
  `scripts/unguarded-mutators.json`** (gate: `scripts/check-unguarded-mutators.py`, CI). Read the
  register before flagging a permissionless function; flag anything the gate reports UNCLASSIFIED.
  Open items that are NOT by design and await the owner: SCA-L6 (`Auction.startBlacklistAuction` on a
  solvent position) — same sweep doc. SCA-L11 (`LqProfileRegistry` Profile/Native surface) is FIXED
  (2026-09-19, option (1) — the five entrypoints gated `onlyLiquidator`); its five register waivers are
  removed and the gate passes on them.

## Gas-behavioral merge — D1/D2/D3/D10/D13/D14/D15 (PORT-ONLY; owner rulings 2026-09-20)

Owner, 2026-09-20 (board §"OWNER RULINGS: gas-behavioral", verbatim): *"Yes to all 4, seems like
these decisons were agreeed to earlier in the other session anyway."* — accepting **D13**, **B9**
(the P1 batch D1/D2/D10/D14), **B5** (keep D3, REJECT D4) and **B6** (D15). Recorded here so an
audit pass over `merge/gas-behavioral` (and, after it lands, over master) does not re-report the
observable changes below as findings. `.qnt` specs are deliberately NOT extended (PORT-ONLY, rule
N4); `specs/SPEC_MAP.md` carries `LEP.port.stats_event_only`, `LEP.port.transient_result_handoff`,
`LEP.port.inv_packed_config_bounded`, `LQP.port.deferred_settlement`,
`LQP.port.inv_grow_never_reinits_live_tier`, `DBT.port.decrease_only_skips_check`;
`specs/CAPITAL_LOSS_SURFACE.md` carries §GB (GB-D10/GB-D13/GB-D14/GB-D15).

- **`statsLength()` / `statAt(uint256)` are GONE and liquidation history is unbounded (D1).** →
  By design. Nothing on-chain ever read the ring (`contracts/`, `contracts/lens/`, `script/` sweep
  clean); `_appendStat` still emits `StatsAppended(positionId, owner, outcome, debtRepaid)` at the
  identical point in the cascade. Do NOT flag the missing views as interface drift, the unbounded
  log as a griefing surface (logs are not state), or `LiquidationEvent.blockTime` /
  `.timerStartedAt` as dropped fields — the log's own block timestamp replaces the former and the
  latter was never read. `Cdp.liquidationStatsLength` is a SEPARATE counter and is untouched, as is
  `lastLiquidationTimestampForAsset` (read on-chain by `LtvDisco.completeUnstake`). PORT
  DIVERGENCE, tracked as a two-repo follow-up: `specs/quint` still models `liquidation_stats`
  (qnt:110) and `inv_stats_capped` (qnt:805); the Solidity lifting
  (`LiquidationEngineInvariants.inv_stats_capped`, `Config.stats_cap`) is already deleted because
  the only thing left that could feed it was a literal written by a test.
  `contracts/invariants/Invariants.sol` keeps `InvariantId.LE_stats_capped` deliberately — it has
  zero callers and removing one entry renumbers every later id across all organs.

- **`lastLiquidationResult()` returns the empty tuple outside the liquidating transaction (D3).**
  → By design. The record moved to EIP-1153 transient storage; its ONLY consumer is `Cdp.liquidate`,
  which reads it back in the SAME transaction immediately after the synchronous call returns. The
  getter's signature, its in-transaction values and the CDP readback are unchanged. Do NOT flag the
  post-transaction emptiness as lost state or as a reentrancy weakening — reading after return is
  what avoids a reentrant callback into the CDP's `nonReentrant` frame. **Integration note
  (2026-09-20):** master's recall-only Disco-clock rule is preserved exactly — the stamp condition
  is `if (!p.recallOnly || _lrFullyLiquidated)`, reading the transient scalar written six lines
  earlier, which is the same value at the same instant as master's `_lastResult.fullyLiquidated`.

- **`Cdp.repayPropagation` no longer exists (D2).** → By design. It was write-only state (5 slots
  per liquidation); the cascade is synchronous, so `active` was never observable as `true` by
  anything outside the call frame. Do NOT flag the missing public getter as removed
  functionality. Seed-corpus anchor CDP-C-6 was re-anchored on
  `// [STEP 4.5: F1 — settle from the engine's reported result.` and re-pointed at
  `_applyPartialLiquidation` / `_closePositionFully`.

- **`Debt._checkInvariants()` is skipped on decrease-only paths (D10).** → By design. A monotone
  decrease of `outstanding` cannot cross a ceiling the pre-state already satisfied. Every
  INCREASING path still asserts. Do NOT flag it as a missing postcondition; DO flag any future
  edit that makes one of those paths non-monotone.

- **`updateQueue` growing the tier window does not re-initialise a live tier (D13).** → By design
  (owner-accepted 2026-09-20). Accepted side effects, both intended: a shrink→grow round trip is
  now a true no-op (the accidental claim-inflation lever is gone), and `getSlot().productSnapshot`
  on a re-exposed live tier returns the DRAWN value, not `1e18`. A reader that assumed `1e18`
  meant "fresh tier" is the defect, not this.

- **A bidder's payout can differ from the eager path by wei-level rounding (D15).** → By design and
  owner-accepted (B6, 2026-09-20). Deferred settlement means a liquidation RECORDS a draw and the
  next bidder action FOLDS it; the deviation is join-time snapshot ROUNDING, goes either direction,
  is bounded per operation, and strands as escrow dust. Worst measured case 9,859 wei against a
  378e18 bid. It is NOT steerable — a 200-round attacker test drives join/retract/claim ordering
  and cannot force the sign. Do NOT re-report it as a fund-loss finding; DO report any deviation
  that exceeds the differential suite's asserted bound. The old "bid arrays stay bounded" property
  is replaced by LAZY COMPACTION of dead records on claim/retract.

- **Three `LiquidationEngine` config fields revert `ConfigValueAboveCap` instead of accepting any
  `uint256` (D14).** → By design. D14 packs `liqDebtMinimum` / `residualDustValue` into `uint96`
  and `liquidationDelay` into `uint64`; an unbounded setter would TRUNCATE on the cast. The bound
  is applied on EVERY write path including the CONSTRUCTOR's narrowing of
  `MembraneDeploymentDefaults.RESIDUAL_DUST_VALUE` / `DEBT_MINIMUM` (refuter gap, closed on the
  branch by `6cc99e56`). Both constants are compile-time, so solc folds the two comparisons away —
  0 B, 0 gas — and a future defaults change reverts the deploy instead of storing a wrapped value.

- **D4 / D4-narrow (the per-liquidation oracle price memo) is REJECTED and absent.** → Owner ruling
  B5, 2026-09-20. There is no memo, no `_liqMemoGate`, no `_memoRead`/`_memoWrite`: every price read
  on the liquidation path goes back to the live oracle exactly as master has it. Reason on record:
  the memo blinds the `AssetFrozen` breaker mid-cascade, weakens the post-op assert, and its ceiling
  is −7,342 gas by construction. If an audit finds memo code, that is a REGRESSION, not a design.

- **G4a / G4b (`armTimer`/`armTimers`, armer fee share) are NOT merged — ruling B7 is still OPEN.**
  They were built on `proposal/liquidation-gas-behavioral` and reverted out of `merge/gas-behavioral`
  on 2026-09-20: never owner-ruled, and the branch's own measurement puts engine + G4 +
  stable-collateral ≈510 B OVER EIP-170. Do not treat their absence as a dropped feature, and do not
  re-land them without (a) an owner ruling on the armer share and the +918 gas it costs every
  fee-paying liquidation even at share 0, (b) a `specs/CAPITAL_LOSS_SURFACE.md` row for
  `armer_fee_share` written BEFORE the handler, and (c) a size pass.

- **`Collateral.currentMaxLTV` moves at most 5 pp per 14 days, in BOTH directions, and an asset's
  line can lag its `targetMaxLTV` for months.** → By design. OWNER RULING 2026-09-22 (board entry
  "LTV changes get a 5% CHANGE CAP"): *"It should be a 5% change cap"* + *"I want defaults"*, and
  the in-window direction lock verbatim: *"the LTV can move within the update window but it can't
  move lower if it's moving down and it can't move higher if it's moving up; it can pull back but
  it can't push harder in either direction."* It REPLACES the 2026-09-20 ruling's bare 14-day
  decrease delay. Mechanism: per-asset `{applied, committed, windowStart}`;
  `currentMaxLTV = applied + committed × min(1, elapsed/14d)`; permissionless `pokeLtv` settles an
  elapsed window and arms `clamp(target − applied, ±5e16)`; inside an open window `committed` may
  only shrink toward 0. `_registerAsset` seeds `applied = temp_ltv` on every path, so the day-90
  onboarding expiry, the 1000-MBRN Disco supply-floor cliff (both directions) and an auction slash
  all RAMP rather than step.
  **PORT-ONLY (N4), and the parity picture matters here because all three sources disagree**
  (`docs/LTV-CHANGE-PARITY-AUDIT.md`, 2026-09-21): committed Rust `new-age-cdp` has NO delay and NO
  step — the CDP reads a static owner-set basket `max_LTV` and never queries the Disco average at
  all (`cdp/src/query.rs:795-797` "static, governance-only"); the QUINT spec has a per-deposit
  14-day switching intent on LOWER-slot moves only (`ltv_disco.qnt:17-21`), which is a different
  object (per deposit, not per asset); and the UNTRACKED Rust `contracts/collateral/` state machine
  does the OPPOSITE downward — its WAITING state tracks Disco exactly, so a staged decrease can
  DEEPEN mid-stage (`LTV_STATE_MACHINE.md:70-73`), which this rule explicitly forbids. A parity
  audit must NOT flag the glide as drift against any of the three, and must not "fix" it toward the
  untracked Rust.
  **Do flag**, as genuine regressions: any protocol path that gates solvency, borrowing or
  liquidation on `targetMaxLTV` instead of `currentMaxLTV`; any write that leaves
  `|committed| > 5e16`; any path that lets `committed` GROW inside an open window or reverse sign
  without a window close; any registration path that does not seed the glide (an unseeded asset
  silently degrades to the old instant-jump behaviour); and any caller of `currentMaxLTV` on a
  state-changing path that does not `pokeLtv` first.
  **Known and accepted asymmetry** (`specs/CAPITAL_LOSS_SURFACE.md` COL-G1(c)): the SETTLED line
  (`applied`) provably moves ≤ 5 pp per window, but the LIVE line can drop by up to a further step
  in one block when an in-flight, not-yet-settled RISE is revoked by a pull-back. It can never fall
  below `applied`. That is the ruling's "it can pull back", not a bug — do not re-report it as a
  5 pp bound violation.
  Canonical: owner ruling 2026-09-22; `contracts/Collateral.sol` (`targetMaxLTV`, `currentMaxLTV`,
  `pokeLtv`, `_seedGlide`); `contracts/lib/Constants.sol` (`MAX_LTV_MOVE_PER_PERIOD`,
  `LTV_GLIDE_PERIOD_S`); `specs/CAPITAL_LOSS_SURFACE.md` §COL-G; `docs/LTV-CHANGE-PARITY-AUDIT.md`
  §7.

- **`Cdp.accrue` no longer asserts per-position solvency, and `repay` / `deposit` succeed on a
  position that is ALREADY above its liquidation line.** → By design. OWNER APPROVAL 2026-09-22
  ("yes"), closing `docs/LTV-CHANGE-PARITY-AUDIT.md` §3 row 5b. Invariant B
  (`_assertPositionSolventPostOp`) was ABSOLUTE: it re-derived solvency from the LIVE
  `currentMaxLTV` and reverted on any under-collateralized result, whatever the operation did.
  Combined with master's `liquidate` gating on the STORED snapshot, a live LTV drop BRICKED the
  position — partial repay reverted, `accrue` reverted, `withdraw` reverted, and `liquidate` still
  called it solvent, so it could be neither cured nor liquidated. Only a 100% repay passed, via the
  `debtValueUSD == 0` early return.
  The assert is now a NO-WORSE rule: it reverts only when the position is under-collateralized AND
  the operation RAISED the debt/backing ratio (compared by cross-multiplication, no division).
  `increaseDebt` and `withdraw` worsen by construction, so their behaviour is UNCHANGED — this does
  not loosen the check that Invariant B was written for. `deposit`, `repay` and a partial
  `closePosition` improve the ratio, so they are now always passable: they are the CURE path.
  `accrue` drops the assert outright — interest accruing past the line is the expected
  pre-liquidation state, not an invariant breach, and solvency is enforced at `liquidate`, which
  now refreshes the line before its gate.
  **Do flag** any caller that passes a pre-op reading taken BEFORE `_pokeLtvGlides` (the two
  readings must see the same line or a mid-tx line move gets blamed on the operation), or taken
  before `_accruePosition` on `repay`/`closePosition` (charging pre-existing interest to the
  repayer re-creates the brick).
  Canonical: owner approval 2026-09-22; `Cdp._assertPositionSolventPostOp`, `Cdp._ratioWorsened`,
  `Cdp._solvencyPair`, `Cdp.accrue`; `specs/CAPITAL_LOSS_SURFACE.md` §COL-G.

## Global senior tranche (PORT-ONLY; owner ruling 2026-09-27)

Memo: `docs/GLOBAL-SENIOR-TRANCHE-DESIGN.md`. CAPITAL_LOSS_SURFACE §GS.

- **An `enterVault` with EMPTY tranche arrays succeeds** and credits the tranche key
  `GLOBAL_SENIOR = bytes32(type(uint256).max)`. That is the untranched entry path, not a
  validation bypass. The key is unregistrable in Collateral, so every asset-validated
  entrypoint (`enterVault` arrays, `addRevenue`, `repayUserDebt`, `transferDepositOwnership`,
  `requestTrancheUpdate`) rejects it — GS shares come only from the empty-array path, and GS
  positions cannot be repaid-from / transferred / switched in v1 (OPEN O-GS-1).
- **Allocation is by decaying RevDist senior revenue, not by asset count or debt.**
  `E_a = G·w_a/W`, 30-day half-life on a global grid. A listed asset that has never paid
  interest through the RevenueDistributor gets NO global-senior coverage; a donation via
  `addRevenue` from any other caller buys no weight. Lag (weeks) behind debt is accepted.
  Don't flag "new asset uncovered until its first revenue" or "equal assets weighted
  unequally".
- **GS never covers an onboarding asset and is not in `trancheTotalStaked`** (the onboarding
  borrow cap). A GS exit is never intent-gated or onboarding-locked. (RULED 2026-09-28,
  O-GS-3: owner confirmed coverage starts at window end — do not re-flag.)
- **Explicit seniors can exit before a visible loss and leave GS first in line.** Senior
  tranches are liquid by design; GS's loss per event is capped at `E_a` regardless. (OPEN
  O-GS-4: optional post-graduation ramp.)
- **A residual beyond the senior layer opens TWO claims** — `(asset, e)` and
  `(GLOBAL_SENIOR, e')` — split by the capital each had at risk. GS holes heal only through
  the global largest-first recap (`refillLargestFirst`); the per-asset FIFO
  `refillSeniorClaim` is never called with the GS key. Don't flag "GS hole not in FIFO".
- **GS inherits H8 and the tithe-ledger π model unchanged.** A full GS wipe is only possible
  while a single asset carries all the weight; a tranche that is never wiped never resets π.
- **Still OPEN, pre-existing, amplified by GS (DO flag if touched):** `distributeSwapFees`
  partial lists re-split an omitted tranche's share (O-GS-5); the 64-epoch cursor caps in
  `claimRefill` / `_materializeSeniorSnapshots` (O-GS-6).

## Transmuter paired-asset decimals (owner ruling "whatever the pair asset is", implemented 2026-09-27)

- **Tranche accounting is in CDT base units; the paired leg is scaled by the immutable
  `pairedScale`.** `cumulativePairedDeposited`, `cumulativePairedSwappedIn`,
  `deployedPairedAsset`, `pendingPairedRevenue`, `drawnOf`/`retiredOf` stay in PAIRED units on
  purpose (single-denomination accumulators). Paired payouts floor to whole paired units (dust
  stays in the pool). `cumulativeVolume` mixes raw units and is an unread analytics tape.
- **Vault-family NAV is NOT converted** (`docs/PAIRED-ASSET-DECIMALS-DESIGN.md` O4 still OPEN)
  — do flag any new wiring of a non-18-dec paired asset into CuratorVault / DeploymentVault /
  RedemptionEngine / CuratorRegistry.


## Transmuter tranche moves (R40 fix; owner rulings 2026-10-13)

- **A tranche move is delayed and by value — the Quint `RequestTrancheUpdate` is NOT the
  reference.** `requestTrancheUpdate(from…, to…, vt)` only files a `TrancheMove` switching
  intent; it applies at `executeSwitch` after `switching_period` (>= 7 days, the junior exit's
  delay), in EITHER direction and across asset slots, and only the intent owner executes it.
  The move burns the source shares at the exit price and mints that value at the target
  price. Owner rulings 2026-10-13: (1) any tranche or slot move waits exactly the unstaking
  period; (2) safety over liveness. The spec action (instant, by count, no `total_staked`,
  multi-leg) IS board defect R40 ("zombie senior shares"). Rust `new-age-cdp` has no tranche
  move. Don't flag "diverges from Quint RequestTrancheUpdate", "senior→junior move delayed
  although a senior exit is instant", "move execution is owner-only although ExecuteSwitch is
  permissionless in Quint", or "one leg per intent". Source: SPEC_MAP row
  TRP.port.tranche_move_by_value; `specs/verbose/02-tranche-disco-revenue.md` §2.1.14.
- **A wiped tranche refuses every mint.** `S > 0 ∧ (T + D)·1e9 < S` (T + D == 0, or a price
  below 1e-9 per share) reverts `TrancheWiped` in `_creditTranche` — deposits, untranched
  global-senior deposits and move targets alike. A non-zero amount that would mint 0 shares
  reverts `ZeroSharesMinted`. It reopens when EVERY holder exits (S → 0), or when revenue lifts
  the price to the floor — but only where revenue can reach it. It can NOT for an explicit
  senior tranche the global senior is exposed to (the s:E revenue split sends 100% to G while
  s == 0), nor for the global senior itself (E == 0 while G == 0; `addRevenue(GLOBAL_SENIOR)` is
  invalid in production), and TrancheVault / LqBidderVault never exit zero-value shares on their
  own. Such a tranche (and that vault's deposit path) stays closed. Liveness cost accepted by
  ruling (2); a permissionless reset (sweep exactly-worthless shares after materializing their
  refill snapshots) is an OPEN owner decision (R40 review F2). Don't flag the revert as a DoS.
- **Yield into a share-less tranche goes to the swap-fee pot (R40 review F1/F1b/F6).** When
  S == 0, `_creditYield` books the amount, plus any stake still booked there (a last holder's
  burn rounding), into `undistributedFees` via `_poolOrphanStake` (event `OrphanStakePooled`), and
  returns. `distributeSwapFees` spreads the pot over the tranches that have holders and skips
  share-less ones; a mint at S == 0 sweeps any residue the same way. So the revenue of an empty
  tranche goes to every holder pro rata, not into that tranche. Don't flag it as lost revenue.
  Why not the alternatives: booked as stake, the first mint or tranche move took it whole (review
  PoC: a 10 CDT move came out worth 1,010 CDT; a 1-wei deposit took 1,000 CDT). Refused (the
  first F1 fix), the RevenueDistributor held it, and a 1-wei holder collected every held epoch
  with the permissionless `flushHeld` (F1b: 6,400 CDT junior, 1,600 CDT senior in one block), and
  1 wei of orphan dust in the global senior blocked the asset's whole senior credit (F6).
- **DO flag (still OPEN, pre-existing, not closed by R40):**
  - The wait binds the intent's owner, not the shares (R40 review F3b). The request-time balance
    check is defeated by transferring the shares away (`transferDepositOwnership`) after filing
    and bringing fresh shares before execution: the moved shares waited 3,600 s in the review PoC.
    Rolling staggered intents are the same free option. A per-share reservation at request
    (released on cancel/expiry) fixes it, and should be designed together with R25.
  - R25 (`JuniorExit` budget never expires, no balance check at request) gives an instant junior
    exit forever, so exit + `enterVault(senior)` is an instant junior→senior "move" by value
    (review F3, reproduced 400 days after banking). Exit + re-enter is also instant for a senior
    source by design (post-onboarding senior exit needs no intent).
  - First-depositor rounding (review F4): an attacker holding a 1-wei supply and donating via the
    permissionless `addRevenue` sets one share's value. Smaller deposits now revert
    `ZeroSharesMinted` (a DoS, including TrancheVault deposits); a 1,999 CDT deposit against a
    1,000 CDT donation mints 1 share worth 1,499.5 CDT (25% loss). Fix options for the owner:
    dead/virtual shares on the first mint, a minimum first deposit, or a min-shares-out argument.

## Floating debt index and fixed-rate hook (board Q85; owner rulings 2026-11-12 and 2026-11-13)

- **All floating debt pays ONE rate, read from ONE cumulative index.** Looks like a parity gap:
  Rust keeps a rate and a `rate_index` per collateral asset and weights them by collateral value
  (`membrane-core` @ `c87c2ff`, `contracts/cdp/src/rates.rs:345-456`, `:765-844`). Intentional:
  the port reads one avoidance-rate destination for every asset (HP-35, 2026-07-21), so per-asset
  rates differed only by refresh timing. Owner 2026-11-13: "All debt is supposed to float except
  fixed rates; the rate smoothing was the added predictability." Do NOT flag: the single
  `currentAdaptiveRate` / `rateLastAccruedAt` / `rateIndex`; the additive (not multiplicative)
  index; simple interest; the unused `CAsset.rate_index` / `peg_rate_index` fields.
  → Source: `docs/Q85-FLOATING-DEBT-DESIGN.md` §2 (decision D1); SPEC_MAP `CDP.port.floating_*`.
- **A refresh integrates the OLD rate over the elapsed window.** Looks like a divergence: Rust
  applies the NEW smoothed rate to the elapsed window (`rates.rs:386`, `:427-430`). Intentional:
  a refresh must not re-price time that already passed (memo §2.1, §7). Do NOT flag.
- **A rate source that cannot be read HOLDS the rate on repay / close / liquidate, and REVERTS a
  draw.** Looks like a silent fallback that breaks the revert-vs-no-op policy. Intentional: before
  Q85 only a draw refreshed the rate; with a refresh on every accrual a hard revert would stall
  every repayment and liquidation (owner frame: a liquidation must never stall). The hold emits
  `AdaptiveRateHeld`. Do NOT flag the tolerant branch; DO flag any change that makes a DRAW
  tolerant. → Source: memo §2.2 (decision D2).
- **`Cdp.increaseDebtFixed` / `convertFixedToVariable` / `fixedRateGapOf` / `setFixedRateModule`
  and `IFixedRateDebt` are PORT-ONLY (N4).** Looks like the fixed-rate feature that was removed on
  2026-08-17 coming back. It is not: no protocol pricing, no term, no rollover, no cap ledger. It
  is the Cdp-side hook for a floor-loan module that is NOT built (owner 2026-11-12, register G12
  and G13). Parity audits must NOT flag it as `membrane-core` drift. Both mutators are callable by
  the SET-ONCE `fixedRateModule` only and revert while it is unwired (the deploy default), so the
  surface is dormant until a module is wired. DO verify, before any module is wired: the module
  is the only caller; a draw needs the owner's `positionOperator` approval.
  → Source: memo §5; `specs/CAPITAL_LOSS_SURFACE.md` §Q85.
- **On fixed-rate debt the pool can receive LESS than the floating rate.** Looks like lost lender
  revenue. It is the owner's rule of 2026-11-13: "guarantors don't pay the difference… if fixed
  is ever under floating, it all goes to the normal revenue distributor; if it's ever over, the
  excess goes to the guarantors." The shortfall is readable per position (`fixedRateGapOf`). WHO
  carries it is an OPEN owner question (board Q81) — do not flag the shortfall as a bug, and do
  not treat it as settled either. The fixed-over-floating excess is paid pool-first, cumulatively,
  with no claw-back, as a plain CDT transfer to the module (no callback).
- **A fixed-rate borrower pays no liquidity-stress surcharge.** Looks like a missed charge.
  Intentional (memo decision D4, from FG-9 "the borrower pays the all-in rate F"); flagged for
  owner confirmation in the memo §12.
- **LiqQueue work cap, slot bitmap, premium grid, continuation lane (PORT-ONLY; owner ruling 2026-11-12,
  membrane-board Q68 / R55)** — the port's queue differs from the Rust queue on purpose: (1) a premium value
  is a SLOT INDEX on a non-uniform grid (`LiqQueue.premiumOf`: 10 bp steps below 1 %, then 1 %), so
  `MAX_PREMIUM = 59` and the deploy `LQ_MAX_PREMIUM = 39` are 50 % and 30 %, not drift from Rust's 50 / 30;
  (2) one `liquidate` call stops at a WORK budget and the liquidation resumes on the next call — a call that
  returns before the repay target, leaves the position above max LTV and arms a `continuation` timer is the
  designed lane, not a failed liquidation; `Cdp.liquidate` skips its post-op solvency revert on it;
  (3) a slot with more than 8 bid records is never fully drained and keeps 1 wei; (4) at most 2 waiting bids
  are promoted per call. Do NOT flag these as parity drift. DO flag any change that lets a single call exceed
  the 8M line in `test/gas/LiquidationGasSnapshot.t.sol`. → Source: `specs/SPEC_MAP.md` rows `Q68.port.*`;
  `specs/quint/solidity_lift/lq_work_cap.qnt`; `docs/LIQUIDATION_GAS.md`.
- **H6 is FIXED (owner ruling 2026-11-12)** — the queue premium sets the price (pay-as-bid per slot, Rust
  `bid.rs:607-608`). Three consequences are open design questions, recorded and NOT bugs to re-file: the
  engine accepts any premium the queue holds (a fill at premium ≥ 1 − LTV raises the LTV and the liquidation
  then continues toward a full close); the repay target and the fee cap do not include the premium; and a
  promotion inside `liquidate` can shift a fill to a lower slot than the engine previewed, in which case the
  bidders receive the previewed (higher) collateral. → Source: membrane-board RESULT Q68.

## Q93 fix batch 1 — bounds and deploy set (PORT-ONLY; board Q93; owner rulings 2026-11-13 and 2026-11-15)

- **At most 16 oracle routes of an asset are live; a 17th must out-vote the weakest.** Looks like a
  limit on a permissionless action. Intentional (register R60, owner 2026-11-15: "make it O(1) or cap
  it"): every loop a Disco exit runs over routes is over the live set, so free proposals cannot make
  `requestUnstake` / `completeUnstake` exceed the per-transaction gas cap. While there is room a
  proposal is still free and needs no stake. Do NOT flag `RouteSetFull`, `RouteNotLive` or the
  eviction in `proposeRouteAndVote`. DO flag any new loop over `_routes[asset]` (the append-only id
  list) on a path a staker needs to leave.
  → Source: SPEC_MAP `Q93.port.route_live_set`; `test/regression/R60RoutesCannotLockDiscoExits.t.sol`.
- **A cap vote counts a deposit that aged AFTER its owner voted only after a sync.** Looks like stale
  vote weight: the tally undercounts that voter until `castVote`, `syncVoter` or `sync` runs. Intentional
  (register R136, owner 2026-11-23: "The 512 vote cap is clearly a bug no, we'll always have more voters
  than that"): the vote keeps running sums per (asset, LTV slot, slot epoch) and reads no voter list, so
  `applyCap` cannot grow with the number of voters (R61 stays fixed) and no staker is shut out. The
  undercount harms only the voter concerned, and `syncVoter` / `sync` are permissionless. Stake that
  LEAVES or asks to leave drops out in the same transaction (LtvDisco calls `onDepositChange`). Do NOT
  flag the missing voter list, the missing bound, or `sync` being permissionless. DO flag any path that
  lowers a deposit's voting stake, moves its slot or changes its owner without `_capVoteSync`.
  SUPERSEDES the 2026-11-15 entry "a cap vote counts the deposits the voter held when it LAST VOTED"
  (the 512 bound, `castVoteEvicting`, `pruneVoter`: all deleted).
  → Source: SPEC_MAP `Q97.port.cap_vote_slot_tally`, `Q97.port.disco_cap_vote_hook`;
  `test/invariants/DiscoCapVotingInvariants.t.sol`.
- **A reverting cap-vote hook does not block a Disco exit, and a starved one does.** Looks
  inconsistent. Intentional (owner rule 2026-11-17: a hook must not brick a transaction, fallback not
  a hard gas cap; register R136): `LtvDisco._capVoteSync` calls the hook in a `try` with no gas limit.
  A revert is logged (`CapVoteHookFailed`) and repaired by `DiscoCapVoting.sync`. But a call that
  fails with less than `CAP_VOTE_HOOK_MIN_GAS / 63` gas left reverts (`CapVoteHookStarved`), because
  the caller chose the gas and could otherwise keep its stake counted after leaving.
  → Source: SPEC_MAP `Q97.port.disco_cap_vote_hook`.
- **Stake in Disco slots 91 to 100 does not raise an asset's LTV above 90 %.** Looks like a dead
  range. Intentional for now (register R134, owner 2026-11-17: "Slot range 1 to 100"): the slot is a
  vote and a loss rank. `LtvDisco.targetAverageLTV` still clamps the reading to `MAX_LTV_HARD_CAP`,
  and Collateral clamps to the listing cap. Whether the 90 % clamp on the reading also goes is an
  open owner question (board Q97). → Source: SPEC_MAP `Q97.port.disco_slot_range`.
- **Anyone may prune an expired Disco unstake request, and the prune gives the stake its vote weight
  back.** Looks like a third party changing a staker's votes. Intentional (register R138; owner
  correction 2026-09-10 on the board: a missed window "leaves/reclassifies the assets as bonded
  automatically", required test "LtvDisco expiry restores reservations"). After the window the request
  can no longer be completed. `pruneExpiredUnstakes` then does exactly what the owner's
  `cancelUnstake` does (`_releaseUnstakeRequest`): it deletes the row, releases `depositPendingVt`,
  rescales the route votes and tells the supply-cap vote. No MBRN moves. Do NOT flag the prune being
  permissionless or the restored votes. DO flag any path that deletes an active unstake request and
  keeps its reservation, or the reverse. FIXED, was not by design (register R139, board Q102): two
  requests on one deposit in one block shared a request key, the first row was overwritten and its
  reservation stayed. A counter in the key now makes every key its own. A second request in the
  same block is accepted on purpose (no new revert). DO flag any request key that can repeat.
  → Source: SPEC_MAP `Q101.fix.disco_prune_releases_reservation`,
  `Q102.fix.disco_unique_request_key`; `test/invariants/DiscoCapVotingInvariants.t.sol` T6.
- **Bad debt on an asset with no Disco stake writes no auction row and does not freeze the asset.**
  Looks like a skipped step of BAD_DEBT_WATERFALL §2.1. Intentional (register R137): the freeze lasts
  for the duration of the auction, and with nothing to reserve there is no auction. Only the Auction
  lifts the freeze, when a sale ends, so a freeze with no sale could never be lifted.
  `LtvDisco.queueAuction` returns 0 and the Cdp passes the whole residual to the next sink. Do NOT
  flag the missing `AuctionQueued` event for a zero reservation. DO flag any path that sets
  `assetAuction[a].active` with no open Auction allocation that can lift it.
  → Source: SPEC_MAP `Q101.fix.disco_zero_reservation_no_freeze`;
  `test/invariants/LtvDiscoInvariants.t.sol` `invariant_frozen_asset_has_a_reservation`.
- **A Transmuter exit request expires 2 days after its notice and follows the shares.** Looks like a
  user can lose a right they waited 14 days for. Intentional (register R25 / section 16, owner
  2026-11-15: "Every unstake/exit intent expires after 2 days. The Transmuter exit budget with no
  expiry is a defect."). `requestSwitch` accepts `JuniorExit` and `SeniorOnboardingExit` only; the two
  other kinds credited a budget nothing read. What a junior EARNS during the notice is NOT changed
  and is still an open owner decision. → Source: SPEC_MAP `Q93.port.exit_right_expires`.
- **`Cdp.repay` ignores the `asset` argument for the debt ledgers.** Looks like a dropped parameter.
  Intentional (register R73): the ledgers of the position's stored `borrowAsset` are reduced, so a
  caller (or `Transmuter.repayUserDebt`, which names the tranche asset) cannot leave phantom debt on
  one asset and remove real debt from another. The argument stays in the ABI.
  OPEN, not by design: a position that holds asset A and dust of asset B can name B on a draw and
  skip A's onboarding cap. → Source: SPEC_MAP `Q93.port.borrow_asset_held`.
- **A phi vault's AUM is capped by BOTH the CDT registry bond and its paired escrow.** Looks like a
  double charge. Intentional (register R59, owner 2026-11-15: "the same bond for every vault").
- **A second failure while `owedPhi > 0` takes no new charge.** Looks like a free incident.
  Intentional (register section 13 decision 9): one open incident at a time, so a vault owes at most
  one bond. The rank, the forced declaration and the lock still apply.
- **Staking and Governance are not deployed (register R76, owner 2026-11-15).** `contracts/Staking.sol`
  and `contracts/Governance.sol` stay in the repo and in unit tests. `DeployFullSystem` creates
  neither, grants neither a mint role, and the deploy gate requires `auction.stakingContract == 0`.
  MBRN minters at deploy are Points and Vesting only (register R62). Do NOT flag "Staking has no
  deployed instance" as a wiring gap.

## Q94 fix batch 2 (PORT-ONLY; board Q94; owner rulings 2026-11-19)

- **A liquidation can leave a HIGHER LTV when the liquidation queue filled.** Looks like the
  2026-09-17 barrier ("LTV must not increase") is broken. Intentional (owner 2026-11-19, board Q89
  decision D1 option B: "can't have liquidations waiting for better bids"). The queue is pay-as-bid
  with no premium bound, so a fill above `1 − LTV` raises the LTV. The sell wall is NOT excused: its
  own leg must repay at least the start-of-call LTV per unit of collateral value sold, and a call
  with no queue fill is judged whole, as before. Nothing but the premium grid (50 % at most) and the
  collateral itself bounds the rise. Do not propose a premium bound (register row L3).
  → Source: SPEC_MAP `Q94.port.liquidation_ltv_queue_fill`.
- **The daily mint window is NET, not gross (PORT-ONLY divergence from `organs/debt.qnt` and the Rust
  reference).** Looks like parity drift, and looks like the anti-mint bound was weakened. Intentional
  (register R92): the gross counter let one borrow-and-repay transaction close minting for a day.
  The bound on outstanding debt is unchanged (`≤ start + quota`). A net bound does not cap the gross
  amount minted in a day; the automatic stop (not designed yet) is the planned cover.
  → Source: SPEC_MAP `DBT.port.net_mint_window`.
- **`ProtocolTreasury` has no owner and, at deploy, no way to move a token out.** Looks like funds
  can be stuck. Intentional (register R75, owner 2026-11-19: "the Treasury address should be created
  at deploy since no one owns it"). PORT-ONLY, no Rust analogue. The claim path opens only when a
  sink is attached with `setSink` (once, by the Cdp owner, before the renounce). Where recovered
  tokens go is an OPEN owner decision (board Q94). Do NOT flag "the treasury is not an account".
  → Source: SPEC_MAP `Q94.port.protocol_treasury`.

## Q295 every missed recall is charged, by the dollars missed (PORT-ONLY; board Q288, Q294, Q295; owner rulings 2026-12-23 and 2026-12-24)

- **A vault above the avoidance rate is charged φ when it misses a recall.** Looks like the avoidance
  test was lost. Intentional: the charge is about delivery, the rank is about the ladder. Only a vault
  below avoidance is re-ranked and locked.
- **A second miss in the same incident may be charged.** Looks like a double charge. It pays only the
  difference to the largest miss, so one incident never costs more than one full φ. Without it a
  provoked dust miss would shield the vault from the charge for the real one.
- **A lender can cost a vault up to one φ by asking while a venue is illiquid.** Intentional: the
  vault pays at most the dollars it was asked for and did not deliver, and the money goes to lenders.
