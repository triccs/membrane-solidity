# Split-contract authorization sweep (change-control N12) — 2026-09-17

**Status:** REPORT. Only `SCA-L1` is fixed (owner-approved, branch
`fix/split-contract-authorization`). Every other non-by-design row is
**reported, not fixed** — behaviour changes need owner sign-off.
**Base:** master `3203e8f5`. **Rust:** `membrane-core` @ `new-age-cdp`.
**Gate:** `scripts/check-unguarded-mutators.py` + register
`scripts/unguarded-mutators.json` (every row below is keyed there).

## 0. Rule and method

Owner ruling 2026-09-17: *"Anytime a contract is split up, we need to only allow
the previous contract authorization to use it."* (change-control **N12**.)
A function that was INTERNAL to the original (private fn, reply handler, SubMsg
leg) keeps its ORIGINAL caller set once it becomes `external` on a split-off
piece. The callee's `onlyEngine`/`onlyCdp` gates do not help — they authenticate
the piece the attacker is driving.

| Class | Meaning |
|---|---|
| `DEFECT` | internal-before (or reachable only behind a precondition), permissionless-now, precondition left behind |
| `NEEDS-OWNER` | defect-shaped or policy call; no owner ruling covers it |
| `BY-DESIGN` | was an entrypoint / deliberate keeper function and carries its own preconditions (stated) |
| `SELF` | only ever touches `msg.sender`'s own position / funds / votes |
| `DE-SCOPED` | contract not deployed or ruled dead surface (change-control N7) |

Method: 5 parallel per-family sweeps (mechanical enumeration of every
`external`/`public` non-`view`/`pure` function → per-function origin, pre-split
reach, preconditions, arbitrary-caller effect). Every `DEFECT`/`NEEDS-OWNER`
candidate was (a) re-read at the cited lines by the parent and (b) sent to a
SEPARATE refuter agent. **Nothing in §1 other than `SCA-L1` is test-confirmed**
— they are code-traced. Per N10 they need a PoC before anyone argues severity.

Deployed set = every `new X(` in `script/DeployFullSystem.s.sol` + clone
implementations reachable through a deployed factory. `contracts/qracing/*` is
NOT deployed by `DeployFullSystem` (zero references) — out of scope.
NOT deployed: `Acquisition` (removed by owner ruling,
`script/DeployFullSystem.s.sol:510-523`), `ChainlinkAdapter`, `UniswapV3Adapter`.

## 1. Findings that are not by-design

| ID | Function | Class | One-line |
|---|---|---|---|
| **SCA-L1** | `LiquidationEngine.liquidate(uint256,address)` + 3-arg (`contracts/LiquidationEngine.sol:891,900` @ master) | **DEFECT — FIXED** | solvency gate left on `Cdp.liquidate` (`Cdp.sol:2042-2058`); anyone arms the 8h timer on a healthy position and force-recalls its venue CDT |
| **SCA-L11** | `LqProfileRegistry.registerProfile/deposit/seedNative/fundPot/reelect` (`contracts/LqProfileRegistry.sol:307,378,411,424,691`) | **DEFECT** (availability; code-traced) | costless fake profiles share the `C = 32` slot registry with the production VIRT seed leg; evicting it zeroes the Transmuter-backed virtual liquidation depth for a chosen `(asset, tier)`, permanently |
| **SCA-L6** | `Auction.startBlacklistAuction` → `settleBlacklistAuction` (`contracts/Auction.sol:1016,1075`) | **NEEDS-OWNER** (defect-shaped) | no solvency gate: a SOLVENT position's custody clone (frozen AND non-frozen custodied entries) can be force-sold by anyone; `Cdp.liquidate` refuses the same position |
| SCA-L3 | `LiquidationEngine.clearRecoveredTimer` (`:764`) | BY-DESIGN, residual | direct call skips the `_accruePosition` that `Cdp.liquidate` STEP 2 runs first (`Cdp.sol:2015`); recommend Cdp-only |
| SCA-C6 | `Cdp.ensureUsdcCustody(uint256)` (`contracts/Cdp.sol:1127`) | NEEDS-OWNER (low) | third-party-keyed custody promote/demote; deterministic, no caller-chosen destination — but no ruling text exists for it (its sibling `probeFrozen` has one) |
| SCA-V17 | `RotationStrategist.rotate` (`contracts/vaults/rulevaults/RotationStrategist.sol:135`) | NEEDS-OWNER (open question) | ranks venues by `PassiveVenue4626.convertToAssets`, which is donation-movable by that contract's own design (`PassiveVenue4626.sol:10-11`); no extraction path found, griefing not traced to the end |
| SCA-I6 | `Governance.submitProposal/castVote/endProposal` (`contracts/Governance.sol:251,319,405`) | KNOWN (N7 register) | caller-supplied voting power; blast radius null today — no organ's `governance` is `address(s.governance)` (`script/DeployFullSystem.s.sol:309`) |

### SCA-L1 — `LiquidationEngine.liquidate` (FIXED on this branch)

| Question | Answer |
|---|---|
| Origin | Rust `liquidate` is a CDP entrypoint; solvency check in front (`membrane-core contracts/cdp/src/liquidations.rs:128-130`); the 9 steps are reply handlers — INTERNAL |
| Pre-split reach | only the CDP contract, only after the solvency check |
| Precondition | `CdpInternal.insolvent` at `contracts/Cdp.sol:2042-2058` — stayed on `Cdp.liquidate`; also the post-unfreeze grace gate (`:2005-2011`), price-safety (`:2062-2064`), owner↔position match (`:2001`) |
| Arbitrary caller, pre-fix | (a) `_step1_5_venueRecall` recalls the borrower's deployed venue CDT and burns it against their debt on a HEALTHY position (pinned green by `test/regression/ContainmentChainRecall.t.sol:318-320` @ master — 10% LTV, `vm.prank(KEEPER)`); (b) Step 2 classifies `TimerStarted` (`LiquidationEngine.sol:1396-1426`) ⇒ delay timer armed while healthy ⇒ first band entry ≥8h later classifies `DelayExpired` and SEIZES with no window |
| Proof | `test/regression/N12EngineCallerGate.t.sol` — pre-fix PoC form (see commit history) then regression form |
| Fix | `onlyCdp` (`msg.sender == address(positionView)`, fails closed while unwired) on the 3-arg entry; 2-arg overload DELETED (once Cdp-only it could only mis-route the keeper fee to the Cdp — the Min-2 bug); `_assertConformance` staticcall probe in both deploy scripts |

### SCA-L11 — `LqProfileRegistry` Profile/Native surface (NOT fixed)

| Question | Answer |
|---|---|
| Origin | Not a port (no Rust analogue). Born as a "standalone registry + invariant fuzz" (`82905694`, 2026-07-21); the PRODUCTION LegBid book (`legElect` …, `onlyLiquidator`) was merged into the same contract later (`ed6b06a6`, 2026-07-25) and shares `slotRegistry` / `legActive` with it |
| Gates | none on the 5 functions; the file never pulls a token — `amount` is a self-declared number; `Profile` has no owner field (`:131-152`) |
| Left-behind precondition | the production seed is reachable only via `Transmuter.toggleLqBid → LiqQueue.submitVirtualBid → lqRegistry.legElect` (`onlyLiquidator`) → `_seedVirtual` (`:467`) → `_placeSeedLeg` (`:515-534`); the fake path writes the SAME `slotRegistry[_slot(asset,tier)]` with the SAME size-eviction (`:347-366`) |
| Arbitrary caller today | fill a slot with 32 fake profiles of huge `amount` (pad a dummy second leg to dodge the combo dedupe — technique already in `test/Hp50SharedPrincipal.t.sol:693-727`): a not-yet-created seed starts PAUSED, an existing smaller seed is evicted (`legActive[seed][asset] = false`). `_seedDepthOf` then returns 0 (`:853-860`) ⇒ `legDepthAt`/`legSupply` (read by `LiqQueue.liquidate`) report no virtual depth for that tier. `slotRegistry` never shrinks and `reelect` requires `reg.length < C` (`:699`) ⇒ permanent |
| What it is NOT | not an overstatement/insolvency bug — the never-overstate invariant holds. `03-KNOWN-BY-DESIGN.md:233-241` blesses permissionless registration on that invariant; the invariant test's own note (`test/LqProfile/LqProfileRegistryInvariants.t.sol:428-444`) calls the surface "currently HARMLESS" reasoning only about `physIn`/`potFunded`. Neither covers slot eviction |
| Unknown | what `LiqQueue` does with zero virtual depth (under-fill vs reroute to PHY bids) was not traced; NO PoC run |
| Options for the owner | (1) gate the five to `onlyLiquidator`/delete them from the deployed contract (move to the test harness); (2) give the seed leg a reserved, non-evictable registry seat |

### SCA-L6 — blacklist auction on a solvent position (NOT fixed)

```diff
  same state: issuer-frozen custody clone + non-frozen collateral that covers the debt
  Cdp.liquidate(pid, owner)                     Auction.startBlacklistAuction(pid)
+   post-unfreeze grace        Cdp.sol:2005       – none
+   insolvent(frozen @ 0)      Cdp.sol:2042       – none          <-- missing precondition
+   per-asset price-safety     Cdp.sol:2062       – none
    STEP 7 auto-start (try/catch)                 extraction wired / no live auction /
                                                  isPositionCollateralFrozen   Auction.sol:1017-1019
  terminal  routeFrozenToBadDebt   : EVERY entry must be frozen   Cdp.sol:4058-4071   [guarded]
  terminal  extractFrozenCollateral: "No solvency assertion here" Cdp.sol:3984-3986   [unguarded]
```

| Question | Answer |
|---|---|
| Origin | PORT-ONLY, no Rust/Quint parity (`Auction.sol:63,984`). History is the REVERSE of N12's usual shape: `startBlacklistAuction` was already permissionless (`ccd0d243`); the gated caller (`Cdp.liquidate` STEP 7, `Cdp.sol:2203-2233`) was wrapped around it later (`74b0c183`) and the gate never propagated |
| Owner rulings that exist | 2026-08-25: "any blacklisted asset must reach the auction"; keep a permissionless keeper lever. All quoted texts assume the freeze CAUSES insolvency (`specs/FROZEN_COLLATERAL.md:136-138,213-216`); none addresses a position whose frozen asset the protocol does not need. `specs/CAPITAL_LOSS_SURFACE.md:204` (CU-4) mitigates a FORGED verdict only |
| Arbitrary caller today | opens the auction on a solvent position. Lot = the WHOLE clone, every custodied entry frozen or not, at oracle value (`Cdp.sol:3623-3651`). Dutch price decays 1%/36 s from face to a 1%-of-face floor in ≈59 min (`Auction.sol:150,1283`; `script/DeployFullSystem.s.sol:403-410`), window 7 d. Settlement removes the custodied entries, repays debt with proceeds, excess → owner (`Cdp.sol:3996-4008`). Price is set by bidder competition, floor is the no-competition worst case. `sendExcessTo` is `p.owner`, not caller-influenceable |
| Zero-debt, all-frozen position | unsold ⇒ `routeFrozenToBadDebt` SUCCEEDS with `badDebt = 0`: collateral accounting deleted, `exists = false`, clone detached to treasury/owner (`Cdp.sol:4150-4158`). Untested |
| Mixed healthy position, unsold | `routeFrozenToBadDebt` reverts `FrozenRoutingRequiresAllFrozen` — the auction record WEDGES (settle expired, cancel refused while frozen, conclude reverts); blocks only a re-start |
| Stale NatSpec | `Auction.sol:1011-1015` says no permissionless entrypoint can plant `observedFrozen`; `Cdp.probeFrozen` (`Cdp.sol:3547`, write `:3577`) does. `probeFrozen`'s own guards were verified sound (recipient is never caller-chosen; ≥400k gas floor before the probe, `lib/SeizureTransfer.sol:60,157-207`) |
| Live exposure | LOW today: `DeployFullSystem.s.sol:968-983` registers NO custodied denom ⇒ no clones ⇒ face 0 ⇒ settle reverts `NothingToAuction`. One `setCustodiedDenom` call away |
| Options for the owner | **(1) is NOT safe as first written** — see the reachability trap below. (1a) gate the VALUE TRANSFER rather than the start: require `insolvent(frozen @ 0)` in `settleBlacklistAuction` / `extractFrozenCollateral`, leaving the window free to open and expire into the write-off; (2) restrict the lot to FROZEN entries only — does not touch reachability, now the cleanest; (3) require insolvency at start AND add a separate permissionless write-off entry for an all-frozen position; (4) rule it intended. |
| Reachability trap (found while writing the PoC, 2026-09-18; parent-verified) | `Cdp.routeFrozenToBadDebt` is `onlyAuction` (`Cdp.sol:4041`) and its ONLY call site anywhere in `contracts/` is `Auction.sol:1124`, inside `concludeUnsoldBlacklistAuction`. So a solvency gate on `startBlacklistAuction` removes the only write-off path a frozen-but-solvent position has, re-opening the PHASE-C wedge that the 2026-08-27 zero-face escape was created to close (`Auction.sol:1023-1033`). |
| Decay detail | the ≈59 min floor holds ONLY because the deployed config sets `desiredAsset == mbrnDenom`, which zeroes the delay window (`Auction.sol:1272`; `script/DeployFullSystem.s.sol:403-410`) — exactly 98 ticks × 36 s = 3,528 s. A fixture with a different `desiredAsset` adds `delayWindowM * 60` first; do not read timings off such a fixture. |
| Severity bound (CORRECTED 2026-09-18 by the refuter pass; parent-verified) | the "99% of face" figure is the INATTENTIVE-borrower bound, not the economic one. `settleBlacklistAuction` (`Auction.sol:1075`) has NO guard against the position owner settling, and excess proceeds go to `sendExcessTo == p.owner` (`Cdp.sol:4008`) — so a borrower who is watching AND holds ~face-value CDT can buy their own lot and cap the loss at the discount accrued so far (≈1% at t0). What remains real: the griefer pays only gas to force an adversarially-timed liquidity demand on a SOLVENT borrower, who must either post ~99% of face immediately or wait for a cheaper price and risk a third party taking the lot (including the non-frozen custodied entries). Quote the ≈1% figure to the owner, not 100x. |

### SCA-L3 — `clearRecoveredTimer` residual

Permissionless by its NatSpec (`LiquidationEngine.sol:757-763`): requires an
armed timer and `currentLtv <= avgMaxLtv`. `Cdp.positionCollateral` computes
`currentLtv` from STORED debt (`Cdp.sol:4283`, no accrual), while the designed
caller `Cdp.liquidate` accrues first (`:2015`). A borrower in the band only by
interest accrued since the last touch can clear their own timer. Bound: arming
the timer itself accrues, so the staleness is ≤ interest over the episode
(10 %/yr × 8 h ≈ 0.9 bp of debt). Borrower-favourable, tiny. Making it Cdp-only
loses nothing (`Cdp.liquidate` on a solvent armed position already forwards to
it, `:2044-2055`) and closes the residual. Registered `permissionless-by-design`
pending that call.

## 2. Full table — unguarded state-mutating externals

`K` = keyed: `S` self, `T` third-party / protocol-global.

### 2.1 Credit core (66 mutators scanned, 58 gated, 8 unguarded)

| ID | Function (file:line) | K | Origin | Preconditions carried here | Arbitrary caller can | Class |
|---|---|---|---|---|---|---|
| SCA-C1 | `Cdp.deposit(uint256,address,Fund[])` `Cdp.sol:1348` | T | Rust `cdp/src/contract.rs:146` `ExecuteMsg::Deposit` — entrypoint | owner↔id match `:1378`; caller pays | add own collateral to any position | BY-DESIGN (owner-ruled acceptable 2026-09-17, dust class-pinning) |
| SCA-C2 | `Cdp.repay(uint256,address,uint256,bytes32)` `:1836` | T | `contract.rs:197` `Repay` — entrypoint | owner↔id match `:1843`; caller pays | repay anyone's debt with own CDT | BY-DESIGN |
| SCA-C3 | `Cdp.liquidate(uint256,address)` `:1995` | T | `contract.rs:247` → `liquidations.rs:38` — THE entrypoint | grace `:2005`, accrue `:2015`, insolvency `:2042-2058`, price-safety `:2062` | liquidate an insolvent position | BY-DESIGN |
| SCA-C4 | `Cdp.accrue(address,uint256[])` `:2617` | T | `contract.rs:219` `Accrue` — keeper entrypoint | existence; post-op solvency assert `:2632` | advance interest bookkeeping | BY-DESIGN |
| SCA-C5 | `Cdp.setPositionOperator(address,bool)` `:1319` | S | PORT-ONLY (operator primitive, 2026-07-06) | writes `positionOperator[msg.sender][·]` only | approve operators for own positions | SELF |
| SCA-C6 | `Cdp.ensureUsdcCustody(uint256)` `:1127` | T | PORT-ONLY (custody) | existence `:1129`; `_reconcileCustody` is a pure function of value vs `CUSTODY_VALUE_FLOOR`; refuses to demote a frozen clone `:3463` | force a custody sync on any position | NEEDS-OWNER (low) |
| SCA-C7 | `Cdp.probeFrozen(uint256,bytes32)` `:3547` | T | PORT-ONLY; owner requirement 2 of 2026-08-25 | holds-denom, holder derived from state, no recipient arg, 400k gas floor | flip `observedFrozen` only to the TRUE verdict | BY-DESIGN (owner-ruled) |
| SCA-C8 | `PositionCustody.initialize(address)` `lib/PositionCustody.sol:147` | — | PORT-ONLY clone bootstrap | one-shot; every call site clones + initializes atomically (`Cdp.sol:3341`, `Collateral.sol:527`) | nothing (no window) | BY-DESIGN |

Gated hooks verified: `Cdp.recordPendingBadDebt/applyVenueRecall/markVenueLiquidationFailed/accrueAndReadDebt/pullFee/sellCollateralViaWall` → `onlyEngine` (`Cdp.sol:903-906`); `handleAuctionShortfall/extractFrozenCollateral/routeFrozenToBadDebt` → `onlyAuction`; `setAssetToken` owner|ltvDisco `:1040`; `setVotedSupplyCap` `:1244`; `forwardInterestRevenue` self-call `:3825`; `Debt.*` → `onlyCdp` (`Debt.sol:150-153`), `burnAgainstBadDebt` auction-only `:320`; `Collateral.maybeOnboard` ltvDisco-only `:212`, `acquireClone/releaseClone` `onlyCustodyCdp`; `PositionCustody.*` `onlyCdp`; `MembraneToken.mint/burn` role-gated. With `SCA-L1` fixed the `onlyEngine` hooks are no longer drivable by an arbitrary caller.

### 2.2 Liquidation (80 scanned, 55 gated)

| ID | Function (file:line) | K | Origin | Preconditions carried here | Arbitrary caller can | Class |
|---|---|---|---|---|---|---|
| SCA-L1 | `LiquidationEngine.liquidate` ×2 | T | Rust reply chain — internal | none | see §1 | DEFECT — FIXED |
| SCA-L2 | `LiquidationEngine.setInstantLiquidationMode(uint256,bool)` `:728` | S | PORT-ONLY, owner-ruled 2026-08-14 | key is `_timerKey(msg.sender, id)`; `ModeChangeWhileAtRisk` `:730,735` | set a flag under own key only; the engine reads the key of the Cdp-verified owner (`:1329-1332`) — after `SCA-L1` an attacker can no longer even supply a foreign `owner_` | BY-DESIGN |
| SCA-L3 | `LiquidationEngine.clearRecoveredTimer(uint256,address)` `:764` | T | PORT-ONLY SavedByDelay bookkeeping | armed timer `:767`; `currentLtv <= avgMaxLtv` `:769-771` | clear a recovered position's stale timer | BY-DESIGN (residual §1) |
| SCA-L4 | `LiqQueue.depositForBidding :933, withdrawBiddingPrincipal :938, electLeg :966, retractLeg :973, submitBid :1150` | S | Rust liq-queue bid entrypoints | caller-funded | bid with own CDT | SELF |
| SCA-L5 | `Auction.swapForFee :485, fulfillBadDebt :668, buySuppliedMBRN :757` | S | Rust `auction/src/contracts.rs` — ungated there too | caller pays CDT | buy at the auction price | BY-DESIGN |
| SCA-L6 | `Auction.startBlacklistAuction :1016, settleBlacklistAuction :1075` | T | PORT-ONLY | frozen verdict only | see §1 | NEEDS-OWNER |
| SCA-L7 | `Auction.cancelBlacklistAuction :1108, concludeUnsoldBlacklistAuction :1118` | T | PORT-ONLY | un-frozen check `:1110`; expiry `:1121`; route requires ALL entries frozen | cancel once unfrozen; write off an all-frozen expired lot (zero-debt case: §1) | BY-DESIGN (rides SCA-L6) |
| SCA-L8 | `RedemptionEngine.fulfillClaim(uint256)` `:188` | T | PORT-ONLY crank | strict seniority `:194`; pays `cl.lender` only | crank the senior claim | BY-DESIGN |
| SCA-L9 | `UniswapV3SellWallRouter.sellToCdtFrom` `:203` | S | net-new | caller-funded, oracle floor | swap own tokens | SELF |
| SCA-L10 | `LqBidderDeployer.deploy`, `RuleVaultFactory.createLqBidderVault` (`vaults/rulevaults/RuleVaultFactory.sol:14,79`) | — | PORT-ONLY factories | fixed init code; instance not auto-trusted (`asset()==cdt` ⇒ never redemption-exposed) | deploy an isolated vault | BY-DESIGN |
| SCA-L11 | `LqProfileRegistry.registerProfile :307, deposit :378, seedNative :411, fundPot :424, reelect :691` | T | standalone registry merged with the production leg book | none; no token pulled | see §1 | DEFECT (code-traced) |

Gated hooks verified: `LiqQueue.liquidate` → `positionsContract` = ENGINE (`LiqQueue.sol:1329`; wired `DeployFullSystem.s.sol:662`, asserted `:1281`) — "who can drive the queue" reduced to "who can drive the engine", closed by `SCA-L1`; `LiquidationEscrow.move` `onlyQueue`, `setQueue` wirer set-once; `LiqQueue.submitVirtualBid/retractVirtualBid` `onlyLqTransmuter`; `LqProfileRegistry` leg book `onlyLiquidator` (= LiqQueue) / `seedVirtual` `onlyVirtualSeeder` (= Transmuter); `UniswapV3SellWallRouter.sellToCdt` `onlyCdp`. The router has no raw V3 pool callback (uses periphery `exactInput`).

### 2.3 Tranche / disco / revenue

| ID | Function (file:line) | K | Origin | Preconditions carried here | Arbitrary caller can | Class |
|---|---|---|---|---|---|---|
| SCA-T1 | `LtvDisco.bootstrapAssetIfNeeded(bytes32)` `LtvDisco.sol:3009` | T | PORT-ONLY (Phase O); never internal — born `external` ungated (`19c9d997`) | `assetBootstrapped` idempotence; FoT probe, decimals; with `v3Factory = 0` the asset scores 0 ⇒ starting LTV 0 (`:2843,2979`), no oracle route ⇒ `getPrice` reverts | register an address-cast denom with LTV 0 — griefing only | BY-DESIGN — `specs/AUTONOMOUS_COLLATERAL.md:269,304,1009`; pinned by `test/AutonomousCollateralWiring.t.sol:52-53,139-140` (`RANDO`, post-renounce). The sweep flagged it DEFECT; the refuter killed it: the "capital-at-risk" precondition on `Transmuter.enterVault` is 1 wei and self-satisfying (bootstrap loop `Transmuter.sol:1322-1329` runs BEFORE the registered-asset gate `:1345`). Denom squatting / non-injectivity belongs to the `fix/asset-token-denom-injectivity` lane |
| SCA-T2 | `Transmuter.executeSwitch(uint256)` `:3282` | T | port addition (audit T-4/P-2) | matured intent; credits `intentBudget[i.user]` | advance someone's matured intent | BY-DESIGN |
| SCA-T3 | `Transmuter.claimRefill :1144, enterVault :1291, transmute :1838, repayUserDebt :2774, toggleLqBid :2365, untoggleLqBid :2383, requestSwitch :3259, setAffiliate :3408` | S | Rust transmuter entrypoints | caller-funded / own stake | act on own stake | SELF |
| SCA-T4 | `Transmuter.addRevenue :2713, distributeSwapFees :2594, addToRateHistory :3420, updateVolumeWindow :3465, pruneExpiredIntent :3320` | T | cranks (`updateVolumeWindow` ungated in Rust too, `transmuter/src/contract.rs:1098`) | window / maturity checks; value never goes to caller | crank | BY-DESIGN |
| SCA-T5 | `LtvDisco.submitDeposit :645, depositOnBehalf :811, completeUnstake :949, restake :1054, cancelUnstake :1046, moveDeposit :1129, executeLowerLTVMove :1171, removeAffiliate :2070, voteRoute :2406, unvoteRoute :2426, voteQuoteSwitch :2660, proposeRoute :2376` | S | Rust ltv_disco entrypoints | own deposit / owner check in `_cancelUnstake :1063` | manage own deposit / vote | SELF |
| SCA-T6 | `LtvDisco.claimRevenueForUser :1230, pruneExpiredUnstakes :2098, pruneExpiredLTVIntents :2112, resolveQuoteWindow :2692, recomputeActiveRoutes :2789, pokeOracleSync :2800` | T | cranks | pays `user` never caller (`:1345`); expiry / bootstrapped checks | crank | BY-DESIGN |
| SCA-T7 | `RevenueDistributor.distribute :540, flushHeld :1179` | T | Rust keeper entrypoint | dispersal window `:568` | crank a distribution | BY-DESIGN |
| SCA-T8 | `DiscoCapVoting.castVote, clearVote` (S); `applyCap :220` (T) | S/T | split out of LtvDisco for EIP-170 | own vote; `applyCap` NatSpec "freely callable by anyone" | vote / apply the voted cap | SELF / BY-DESIGN |
| SCA-T9 | `DiscoVault`/`TrancheVault`: `collect` (S); `syncBackingWithdraw, settleLoss/settle, claimRevenue/processRevenue, claimLenderPoints` (T) | S/T | PORT-ONLY vault layer | NatSpec "PERMISSIONLESS" + conservative-direction argument each | crank | SELF / BY-DESIGN |
| SCA-T10 | `TrancheVaultFactory.createTrancheVault :43`, `DiscoVaultFactory.createDiscoVault :43` | — | PORT-ONLY factories | CREATE2, fixed code; "carries no protocol authority" | deploy a vault | BY-DESIGN |

Gated hooks verified (incl. 5 the gate's detector could not see — real allow-lists deeper in the body: `Transmuter.drawForVault/retireForVault` → `_requireListedVault()` `Transmuter.sol:2303-2309` (now a registered gate helper), `Transmuter.exitVault` `authOk` `:1587-1588`, `CuratorRegistry.settlePayment` `isListed[msg.sender]` `:649-650`, `CuratorAllocator.onSharesBurned` `registry.isListed(msg.sender)` `:137-138`): `Transmuter.assignBadDebt` `onlyCdp`; `refillSeniorClaim/refillLargestFirst` `onlyRevenueDistributor`; `LtvDisco.addRevenue/addExcessYield` revdist-only; `addDepositTokenRevenue/sendMBRNForSale/clearBadDebtFreeze` auction-only; `addBadDebt/queueAuction` cdp-only; `SacrificeLedger.on*` ×7 `onlyTransmuter`; `RevenueDistributor.absorbFromReserve/absorbFromPendingRevenue/toggleBadDebtFulfillment` `onlyCdp`. `TranchePotAdapter` is view-only; `FounderRevenue` fully gated.

### 2.4 Infrastructure / auxiliary

| ID | Function (file:line) | K | Origin | Preconditions carried here | Arbitrary caller can | Class |
|---|---|---|---|---|---|---|
| SCA-I1 | `Oracle.tripCircuitBreaker` `Oracle.sol:312` | T | Rust `cdp/circuit_breaker.rs:61` logic relocated | re-reads price on-chain; deviation gate | trip a genuinely deviant asset | BY-DESIGN |
| SCA-I2 | `Oracle.commitMedianPrice` `:1111` | T | port-native | `ANCHOR_UPDATE_INTERVAL` + clamp `:1139-1150` | advance the anchor one clamped step per interval | BY-DESIGN |
| SCA-I3 | `SystemDiscounts.clearDiscountPeriod` `:120` | T | Rust `system_discounts/src/contracts.rs:1094` — ungated there too | only an EXPIRED period | GC | BY-DESIGN |
| SCA-I4 | `PointsSystem.setSacrifice :550, claim :825` (S); `settleWindow :776` (T) | S/T | Rust `points-system/src/contracts.rs:2126` ungated | window closed + not volatile; awards only | crank someone's award | SELF / BY-DESIGN |
| SCA-I5 | `VolatilityTracker.observe :240, observeMany :255` | T | port-native | value read from Oracle; `MIN_SAMPLE_INTERVAL_S` `:286`; 1% floor | push one oracle sample/hr | BY-DESIGN |
| SCA-I6 | `Governance.submitProposal :251, castVote :319, endProposal :405, executeProposal :477, removeCompletedProposal :502` | T | port-native | voting power caller-supplied; `executeProposal` is state-gated (`status == Passed` `:480`) and does `target.call(data)` | see §1 | KNOWN (N7) |
| SCA-I7 | `Staking.stake :218, unstake :268, withdrawMatured :297, restake :327, claimRewards :424, lock :446, refreshLock :461` | S/T | Rust staking | own deposits | — | DE-SCOPED (dead surface, ruling 2026-07-06) |
| SCA-I8 | `Vesting.withdrawUnlocked :330, withdrawVestedUnlocked :397` (S); `finalizeFounderVest :489` (T) | S/T | `vesting.qnt:273-358` | own allocation; vest period ended, no clawback | claim own / crank freeze | SELF / BY-DESIGN |
| SCA-I9 | `OracleTemplateFactory.deployErc4626Unwrap :218, deployExpirySeries :278` | T | port-native; ruling 2026-08-25 (templates owner/vote-evolvable, deploy permissionless) | oracle injected by factory; owner-enabled template kinds; `MachineryCheckFailed` | deploy an adapter of an enabled kind | BY-DESIGN |
| SCA-I10 | `Adapter4626Base.poke()` `oracle/Adapter4626Base.sol:207` | T | port-native | rate derived on-chain, clamped | crank the rate anchor | BY-DESIGN |
| SCA-I11 | `Acquisition.*` | — | — | — | — | DE-SCOPED (not deployed) |

Gated hooks verified: `Oracle.resetMedianAnchor/setRouteOracle` ltvDisco-only; `CapController.updateOnSwap` transmuter-only `:110`; `TwalOracle.recordObservation` writer/owner/gov (no writer wired — inert); `PointsSystem.awardLenderRevenue/awardAffiliateFee/awardCuratorFee/reportCuratorLoss/onDebtAction` organ allow-list (wired `DeployFullSystem.s.sol:735-741`); `Staking.depositFee` allow-list; `Vesting.addVestedTransmutation` proxy-only.

### 2.5 Curator / deployment vaults / rule vaults (all PORT-ONLY, born already split — `fb3f6634`)

| ID | Function (file:line) | K | Preconditions carried here | Class |
|---|---|---|---|---|
| SCA-V1 | `CuratorRegistry.list :505, postBond :530, pokeRank :801` | T | factory-recognized + not listed; caller-funded bond; listed | BY-DESIGN (NatSpec) |
| SCA-V4 | `CuratorAllocator.allocate :77, unwind :111` | S | own `shareOf`/`principalOf` | SELF |
| SCA-V5 | `CuratorVaultFactory.createCuratorVault :82` | — | fixed init code; coverage needs the separate owner allow-list `DeploymentVaultFactory.registerCanonicalCoverageVault :241` | BY-DESIGN |
| SCA-V6 | `CuratorVault.settleProtocolPayment :885, applyCuratorFee :1021, rebalanceBuffer :1152, acceptCap :1212` | T | gains-only / matured pending fee / fixed target / timelock elapsed | BY-DESIGN |
| SCA-V10 | `AlignedVaultBase.applyCuratorFee :287` | T | matured pending fee | BY-DESIGN |
| SCA-V11 | `DeploymentVaultBase.rebalanceBuffer :701, pokeVenueProbe :800, crankRealizedAPR :833, compoundRewards :996, emergencyDivest :762` | T | min-interval / probe-failed window; `compoundRewards` relies on the sell-wall oracle floor | BY-DESIGN |
| SCA-V13 | `DeploymentVaultBase.fulfillIntents :896, extFulfillIntent :907`; `setIntent` (S) | T | target opted in via own `setIntent`; yield-only above the user's checkpoint; keeper fee user-set | BY-DESIGN |
| SCA-V14 | `DeploymentVaultUSDe.claimUnstake :109` | T | `coolingAssets != 0` | BY-DESIGN |
| SCA-V15 | `DeploymentVaultFactory.createVault :312` | — | funded conformance probe + dead shares; not auto-trusted for coverage | BY-DESIGN |
| SCA-V16 | `LqBidderVault.elect :578, syncDeclaredRate :619, compound :769, kickAuction :866, takeAuction :900, distributeInKind :937` | T | static tiers, capped fees, `maxCost`, oracle sale floor — owner ruling 2026-09-02 (dual crank) | BY-DESIGN |
| SCA-V17 | `RotationStrategist.rotate :135, syncSupplyQueue :212` | T | cadence gate, `maxShiftBps`, no owner by design | BY-DESIGN; ranking input open question (§1) |
| SCA-V18 | ERC-4626 surface on `CuratorVault`, `DeploymentVault*`, `LqBidderVault`, `PassiveVenue4626` | S | `CuratorVault._deposit` allocator-only `:670`; withdraw/redeem `receiver == owner == msg.sender` (`CuratorVault.sol:693`, `DeploymentVaultBase.sol:414,439`); OZ allowance on `LqBidderVault` | SELF |

Recall hooks verified gated: `CuratorVault.repayUserDebt :1568` and `DeploymentVaultBase.repayUserDebt :546` → `onlyLiquidationEngine` (CuratorVault derives it live from `Cdp.liquidationEngine()`). These accept the engine — so before `SCA-L1` they too were drivable by anyone THROUGH the engine; after it they inherit the Cdp's gate. `extRecallPull`/`extRecallVenueWithdraw` self-call shims; `CuratorRegistry.creditAum/debitAum` allocator-only; `CuratorAllocator.onSharesBurned` listed-vault-only; `CuratorVault.reallocate` `onlyAllocator`; `serveRedemption` `onlyRedemptionEngine`.

## 3. What the sweep got wrong before verification (N11)

| Believed | Turned out | Killed by |
|---|---|---|
| `bootstrapAssetIfNeeded` is a DEFECT: the "capital-at-risk deposit" precondition lives on `Transmuter.enterVault` | the precondition is 1 wei and self-satisfying; permissionless triggering is a spec obligation with a pinning test | refuter: `git log -S` (never internal), spec `:304`, test `:139` |
| `LqProfileRegistry` fake profiles are inert (NEEDS-OWNER) — no production reader | the production seed leg shares the slot registry and its eviction rule; `_seedDepthOf` reads `legActive` | refuter traced `_seedVirtual → _placeSeedLeg`; parent re-read `:347-366,515-534,853-860` |
| `startBlacklistAuction` is safe because the frozen verdict is unforgeable | true verdict + solvent position is the uncovered case; the lot also includes NON-frozen custodied entries | refuter; parent re-read `Cdp.sol:3623-3651,3984-4008,4058-4071` |
| `concludeUnsold` socialises a healthy position's debt | reverts `FrozenRoutingRequiresAllFrozen`; it only succeeds when EVERY entry is frozen (incl. the zero-debt confiscation case) | refuter, `Cdp.sol:4058-4071` |
| (fix review) the deploy probe "engine rejects a non-Cdp caller" is enough | it asserts only the safe direction (N10): a gate mutated to the wrong principal passes it. Added a pranked Cdp-side staticcall after `stopBroadcast` that must NOT revert `NotCdp` | fix refuter, item 11 |
| (fix review) `address(this)` may be used in a forge script probe | forge reverts "Script contracts are ephemeral" — both deploy sims went red on the first run | `chain.log` SIM1/SIM2 exit 1 |
| (fix review) pranking the invariant handler as the view keeps the suite live | nothing proved it: every catch was empty and `_safety()` is static — vacuous exactly like `LiqQueueInvariants` was. Added `liquidateSuccesses/Reverts` ghosts + `test_handler_actions_land` | fix refuter, item 14 |
| (gate) `Cdp.withdraw`/`increaseDebt` are unguarded | gated by `_authorizedFor(p.owner)` inside an `if (!helper) revert` — the detector only saw statement-form helpers; taught it condition-form + one-level delegate, 3 register entries removed | gate review, item 22 |

## 4. Verification record (this branch)

| Check | Result |
|---|---|
| Pre-fix PoC on master 3203e8f5 (real wiring) | `test_N12_PoC_arbitraryCaller_armsTimerOnHealthyPosition` PASS, `test_N12_PoC_preConsumedWindow_seizesOnFirstBandEntry` PASS — exploit proven (commit 981c3716 body) |
| Converted call sites on the UNFIXED engine | 16 suites, 168 passed / 0 failed (behaviour-preserving) |
| Full suite post-fix (`forge test --skip CuratorAprRate.t.sol`) | 4140 passed / 9 failed / 3 skipped (4152). The 9 failures are PRE-EXISTING on master: 8× `test/UsdcBlacklistAuction.t.sol` (`AssetTokenAlreadyWired("USDC")` — fixture wires USDC twice, `:342` + `:413`; suite uses its own `BL_Engine` mock, file byte-identical to master) and 1× `test/invariants/CoverageContainmentInvariants.t.sol::test_handlerReachesRealCoverage_andIsBlockedOnTheDV` (no engine reference; file and every contract on its path unmodified). Not re-run on a clean master checkout (forge slot contention) — verdict is by diff containment |
| New tests | `test_N12_*` ×4, `test_Liquidate_OnlyWiredPositionView`, `test_Liquidate_UnsetPositionView_FailsClosed`, `test_VenueRecall_ArbitraryCallerReverts_NothingRecalled`, `test_handler_actions_land` — all PASS |
| Deploy sims | first run RED on `address(this)` in the probe (fixed to a dummy address); re-run recorded in the fix commit body |
| `LiquidationEngine` runtime size | 22,205 B (pre-fix artifact, refuter-measured) → **22,181 B** post-fix (`check-sizes.sh`): −24 B, the deleted overload outweighs the modifier. `audit/size-baseline.txt` still says 21,122 (stale, board 2026-09-17 trap 3) |
| `check-unguarded-mutators.py` | self-test OK; full mode with fresh ABIs exit 0 (696 mutators, 478 guarded, 0 UNCLASSIFIED, 0 STALE, 0 ABI mismatch) |

