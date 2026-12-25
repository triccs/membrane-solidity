# Spec: Tranche + Disco + Revenue + Auction layer

**Artifact:** verbose, math-first specification of the four contracts that
implement the **Phase-D bad-debt cascade** in the Membrane Solidity port
plus the depositor-funded MBRN auction and the revenue split.

**Scope:** `Transmuter.sol`, `LtvDisco.sol`, `RevenueDistributor.sol`,
`Auction.sol` (4 contracts; ~6 351 LOC).

**Cite convention:** `Transmuter.sol:L1124` = file:line. NatSpec is quoted
verbatim with three-tick fences. `qnt:NNN` refers to the canonical Quint
spec; `contract.rs:NNN` refers to the Rust source of truth. The audit ID
shorthand (`P-1`, `T-4`, `AUC-D-01`, `RDP-7`, `Pass-B-C-1`, …) cross-refs
the audit reports under `audit/`.

---

## 0. Scope and assumptions

### 0.1 Vocabulary

| Symbol                 | Definition                                                                  |
|------------------------|------------------------------------------------------------------------------|
| `CDT`                  | The protocol stable. ERC-20, mintable/burnable by Debt + auction sites.     |
| `MBRN`                 | The protocol governance token. ERC-20. Sold (never minted) by the auction.   |
| `paired_asset`         | A second ERC-20 the Transmuter swaps 1:1 against CDT with `usage_fee`.      |
| `DECIMAL_FRACTIONAL`   | `MembraneConstants.DECIMAL_FRACTIONAL = 1e18`. The fixed-point unit.        |
| `asset` (`bytes32`)    | A collateral denom key. The Collateral basket validates membership.         |
| Tranche `(asset, j)`   | `j ∈ {true=junior, false=senior}`. Per-asset, per-tier vault.               |
| `vault_token_supply`   | Share count for a tranche; ERC-4626-style.                                  |
| `total_staked`         | CDT-equivalent stake backing the shares.                                    |
| Rate                   | `r(asset, j) := total_staked × DECIMAL_FRACTIONAL / vault_token_supply`.    |
| Disco slot rate         | Q83: each `(asset, slot)` is a share pool; a deposit is worth `vt × slot.mbrn / slot.vt`. A slash lowers `slot.mbrn`, highest slot first. The per-asset loss index `λ(a)` is **[deprecated]** (deleted by Q83). |
| Effective bal          | `raw × (1 - λ(a))` for Disco; `shares × r(asset, j) / 1e18` for Transmuter. |
| Hard-cap (BD §2.4)     | `mbrn_used ≤ mbrn_allocated ≤ mbrn_under_asset_snapshot` per asset.         |
| Global recap           | `BAD_DEBT_WATERFALL.md §5.2` — while any hole is open, 100% of revenue fills the LARGEST open claim across ALL assets first (`Transmuter.refillLargestFirst`, `totalOutstandingHole` gate). Legacy per-asset FIFO `refillSeniorClaim` kept for the held-ledger flush. |
| Disco route            | RevenueDistributor routes the disco-portion unconditionally to Disco; lenders are not a separate destination in this port. |

### 0.2 Translation rules in force (port plan §3)

1. **Bank/Coin → ERC-20**: every Cosmos `info.funds` becomes
   `safeTransferFrom`/`safeTransfer` via OZ `SafeERC20`. Recorded as
   `Tokenfactory.pull` / `Tokenfactory.send` for the contracts whose
   tests still reference the wrapper.
2. **Cross-organ Wasm `query_wasm_smart` → interface call**: every read
   path becomes an `IPhaseD.*` interface view (see `ICollateral`,
   `IDiscoOracle`, `ITransmuterRefill`, …).
3. **Reply-chain → synchronous call**: every Rust `SubMsg` reply ID
   collapses into a direct call. The auction's recursive carry loop
   (`Auction.buySuppliedMBRN`) becomes an internal `while`-loop after
   AUC-Mn-02.

### 0.3 Trust boundaries

- **CDP** is the sole caller of `Transmuter.{absorbFromJunior,
  absorbFromSenior, assignBadDebt}`, of `RevenueDistributor.{
  absorbFromReserve, toggleBadDebtFulfillment, setCdpContract}`'s gate,
  and of `LtvDisco.{addBadDebt, queueAuction}`. Source: per-function
  `onlyCdp` modifier or `msg.sender == cdpContract` guard.
- **RevenueDistributor** is the sole caller of
  `Transmuter.refillSeniorClaim` and of `LtvDisco.{addRevenue,
  addExcessYield}` (the latter via the `revenueDistributor` storage
  slot).
- **Auction** is the sole caller of `LtvDisco.{sendMBRNForSale,
  clearBadDebtFreeze, addDepositTokenRevenue}` (gated via
  `auctionContract`); and the sole caller of `Debt.burnAgainstBadDebt`
  via `debtBurnSite`.
- **LtvDisco** is the sole caller of `Auction.startMBRNSale`
  (gated via `ltvDiscoContract`).

### 0.4 What is intentionally elided

- ~~**Slot data on Disco**: per port plan decision #4 the per-slot vector
  from the Rust source is omitted.~~ **REVERSED by Q83 / defect R57
  (owner ruling 2026-11-13, "Disco obviously needs to be fixed").** The
  slot ladder is on-chain: see §4.10. Memo:
  `docs/Q83-DISCO-LTV-SLOTS-DESIGN.md`.
- **Compound-swap reply chain on Disco**: collapsed to synchronous
  claim per port plan decision #2. The legacy `compoundClaims` slot is
  removed (audit LTV-Mn-03).
- **MBRN minting** is forbidden in either the Rust or port spec — the
  auction sells Disco's existing MBRN pool. The Rust `DebtAuction` Item
  is dropped entirely (`Auction.sol:67`).
- **Rust `WithdrawReserve` operator action** is removed in the port —
  reserve has exactly one exit path, `absorbFromReserve`
  (`BAD_DEBT_WATERFALL.md §1`).
- **TWAP / oracle on the MBRN sale** is elided per BD §2.4 — the
  auction is purely discount-driven. The TWAP config knob
  (`twapTimeframeM`) remains for parity but is unused in the sale path.

### 0.5 Determinism + invariant model

Per PHASE-N1 directive, each contract runs **runtime invariant**
checks at the tail of every state-changing external (`_checkInvariants`
private view; reverts with `InvariantViolation_*` errors). The Foundry
handler runs the **expensive** (`ghost`, iteration-bound) predicates
out-of-band. No defensive `assert`s in business logic — failures
revert with typed errors.

---

## 1. State variables (per contract)

### 1.1 Transmuter

**`TConfig public config`** (`Transmuter.sol:L199`, struct at `:L119-L134`)

| Field                                     | Type      | Cat | Mutator                                   |
|-------------------------------------------|-----------|-----|-------------------------------------------|
| `discounts_contract`                      | `address` | A   | `_applyConfigChange("transmuter.discounts")` (timelocked) |
| `cdp_contract`                            | `address` | A   | `_applyConfigChange("transmuter.cdp")` (timelocked, non-zero gate) |
| `collateral_contract`                     | `address` | A   | `_applyConfigChange("transmuter.collateral")` |
| `acquisition_contract`                    | `address` | A   | `_applyConfigChange("transmuter.acquisition")` |
| `revenue_distributor`                     | `address` | A   | `_applyConfigChange("transmuter.revdist")` |
| `cdt_denom`                               | `bytes32` | A   | `_applyConfigChange("transmuter.cdtdenom")` |
| `paired_asset_denom`                      | `bytes32` | A   | `_applyConfigChange("transmuter.paired")` |
| `usage_fee`                               | `uint256` | B   | `updateOperationalConfig` (owner; capped at `MAX_USAGE_FEE = 1e17`) |
| `affiliate_fee`                           | `uint256` | B   | `updateOperationalConfig` (≤ `MAX_AFFILIATE_FEE`) |
| `send_swap_fee`                           | `bool`    | B   | `updateOperationalConfig` |
| `revenue_distributor_fee_percentage`      | `uint256` | B   | `updateOperationalConfig` (≤ `MAX_REVDIST_PERCENTAGE`) |
| `max_management_fee`                      | `uint256` | B   | `updateOperationalConfig` (≤ `MAX_MAX_MGT_FEE = 1e18`). **Retained but inert (no live reader) post-§6** — validated/settable, surfaced by lens/tests, but no longer read by any live flow (per-user manager machinery DELETED per docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23 — all per-user management consolidates into wrapper-vault families). |
| `switching_period`                        | `uint64`  | B   | `updateOperationalConfig` (≥ `MIN_SWITCHING_PERIOD_S = 7 days`) |
| `switching_execution_window`              | `uint64`  | B   | `updateOperationalConfig` |
| `cdtTargetRatio` (standalone slot, P-19)  | `uint256` | B   | `setCompositionTarget` (owner; ≤ 1e18, `RatioAboveOne`) |
| `compositionLeeway` (standalone slot, P-19) | `uint256` | B | `setCompositionTarget` (owner; ≤ 1e18; 0 ⇒ alignment gate off) |

Cat A fields move only through the 14-day-unlock+2-day-window
`MembraneAccessControl` timelock per `_applyConfigChange` at `:L1960`.
Cat B fields move owner-only.

**Initial:** constructor argument `initialCfg`, validated by
`_validateConfig` at `:L1988`.

**Invariants (subset, formal IDs in §8):**

```
inv_usage_fee_capped     :  config.usage_fee     ≤ MAX_USAGE_FEE
inv_revdist_pct_capped   :  config.revenue_distributor_fee_percentage ≤ MAX_REVDIST_PERCENTAGE
inv_max_mgt_fee_capped   :  config.max_management_fee ≤ MAX_MAX_MGT_FEE
inv_switching_period_floor : config.switching_period ≥ MIN_SWITCHING_PERIOD_S
inv_composition_ratios_capped : cdtTargetRatio ≤ 1e18 ∧ compositionLeeway ≤ 1e18   (P-19)
inv_escrow_never_swappable    : transmute paired→CDT preserves cdt.balanceOf ≥ seniorRefillEscrow  (P-19)
inv_deposit_moves_composition_toward_target : gate-admitted deposits satisfy
    |newRatio − target| ≤ leeway ∨ |newRatio − target| ≤ |preRatio − target|     (P-19)
```

---

**`mapping(address => mapping(bytes32 => mapping(bool => uint256))) public userTranches`**
(`:L203`)
Semantic: `userTranches[user][asset][junior]` = vault-share balance.
Mutated by: `enterVault`, `exitVault`, `repayUserDebt`,
`transferDepositOwnership`, `requestTrancheUpdate`.

**`mapping(bytes32 => mapping(bool => TrancheState)) public trancheStates`**
(`:L206`, struct `:L72-L75`)
`TrancheState = { vault_token_supply, total_staked }`. The per-share
rate is derived `r = total_staked × 1e18 / vault_token_supply`.

**`mapping(bytes32 => mapping(bool => TrancheRateAssurance)) public trancheRateAssurance`**
(`:L210`, struct `:L79-L82`)
Pre-mutation snapshot of `{pre_vault_token_supply, pre_total_staked}`.
Set by `_snapshotRateAssurance` (`:L1998`); consumed by
`_assertRateNonDecreasing` (`:L2009`) which then `delete`s the row.

**`uint256 public totalTrancheStaked`** (`:L213`)
Sum of `total_staked` across every `(asset, junior)`. NO LONGER part of
the swap bound: per the P-19 design-intent correction (2026-07-02),
**tranche capital IS the swap inventory** — stake is a
denomination-blind value claim, and providing `transmute` counterparty
liquidity is what stakers are paid for. The swap and `WithdrawAs.CDT`
bounds reserve `seniorRefillEscrow` ONLY:

```
cdtAvail = cdtBal − seniorRefillEscrow
```

Composition is steered on the DEPOSIT side instead (STEP 4c alignment
gate, §2.1.5a below). See the B-2/B-11 DISPOSITION in
`audit/M1-Cdp-Transmuter-reaudit.md`.

**`uint256 public cdtTargetRatio` / `uint256 public compositionLeeway`** (P-19)
Composition target: desired CDT share of on-hand CDT+paired holdings and
its allowed deviation (both `DECIMAL_FRACTIONAL`-scaled). Set together
via owner-only `setCompositionTarget(target, leeway)` (operational-class,
same tier as `usage_fee`; both capped at 1e18, `RatioAboveOne`).
`compositionLeeway == 0` ⇒ alignment gate disabled (PORT NOTE: Rust runs
it unconditionally; the port gates for pre-prod fixture back-compat).
Emits `CompositionTargetUpdated`. Enforcement: `enterVault` STEP 4c calls
`_ensureDepositAlignment(fundsCdt, fundsPaired)` whenever
`totalTrancheStaked > 0 ∨ acquisitionDepositTotalValue > 0`:

```
target      := max(cdtTargetRatio, deployedPairedAsset / (onHand − acqTotal))   // effective floor
newRatio    := (cdtBal + fundsCdt) / (onHand + deposit)
ok          ⇔ |newRatio − target| ≤ leeway
             ∨ |newRatio − target| ≤ |currentRatio − target|                    // moving toward
else revert DepositMisaligned(newRatio, target, leeway)
```

Mirrors Rust `ensure_deposit_alignment` + `compute_effective_cdt_target_ratio`
(`contract.rs:1733-1793`). Worst-case owner abuse is deposit griefing
(blocking entries), never extraction — swaps/exits ignore these fields.

**`uint256 public acquisitionDepositTotalValue`** (`:L217`)
Acquisition-routed deposit total; read by `Acquisition` via
`ITransmuterAcquisitionView.acquisitionDepositTotal()`.

**Manager subsystem — DELETED** (docs/CURATOR-INCENTIVE-ALIGNMENT.md §6,
RULED 2026-08-23 — all per-user management consolidates into wrapper-vault
families; the per-user manager machinery is DELETED from the base organs).
The `transmuterManager`, `transmuterManagerFee`, `managedUsers`,
`managedUserCount` mappings and the `FeeChangeRequest` struct +
`pendingFeeChange` mapping are removed. **No-dormant-flows resolution:**
`transmuterManagerFee` was a DEAD fee — declared but NEVER charged on any
path — so deleting it also RESOLVES the standing no-dormant-flows violation.
`userPrincipalBase` (T-13) is NOT a manager field and is retained:

| Slot                                            | Semantic                                       |
|-------------------------------------------------|------------------------------------------------|
| `mapping(address => uint256) userPrincipalBase` | user → CDT-equivalent principal (T-13)          |

**Switching intents** (`:L230-L243`):

```
mapping(uint256 => SwitchingIntent) switchingIntents
uint256 nextIntentId = 1
mapping(address => mapping(uint256 => bool)) userIntentIndex
mapping(address => mapping(uint8 => mapping(bytes32 => mapping(bool => uint256))))
    intentBudget
```

The `intentBudget` ledger is the T-4 / P-2 fix. `exitVault` debits the
corresponding entry by the consumed amount in `_requireIntentCovered`.
Quint predicate is `tranche_entry_covered`.

[R25, Q93 2026-11-18 — owner 2026-11-15: "Every unstake/exit intent
expires after 2 days. The Transmuter exit budget with no expiry is a
defect."] `executeSwitch` used to ADD the requested amount, the budget
never expired and `requestSwitch` checked no balance. It is now bound by
`exitRights[user][asset][junior]` (`struct ExitRight {cap, expireTime,
intentId}`), one record per seat:

1. **One live right.** `requestSwitch` reverts `ExitRightAlreadyLive`
   while an earlier request is pending or an executed budget is unexpired.
2. **It expires.** `executeSwitch` SETS the budget and stores the
   request's `expire_time` (`unlock_time + switching_execution_window`,
   2 days at deploy). `_requireIntentCovered` refuses a spend after it.
3. **Tied to the shares.** A request above the caller's share balance
   reverts `InsufficientShares`. `_clampExitRight` lowers the right to the
   new balance at every site that lowers `userTranches` (`_burnShares`,
   `redeemTrancheShares`, `drawForLiquidation`, `repayUserDebt`,
   `transferDepositOwnership`). Shares that arrive later never raise it.

NOT changed: junior revenue during the notice (the other half of R25,
owner decision pending).

**Senior-haircut ledger** (BAD_DEBT_WATERFALL §5, `:L246-L289`):

| Slot                                                                            | Semantic                                              |
|---------------------------------------------------------------------------------|-------------------------------------------------------|
| `mapping(bytes32 => uint256) epochId`                                           | monotone per-asset epoch counter                       |
| `mapping(uint256 => mapping(bytes32 => uint256)) snapshotShares`                | `vault_token_supply` at epoch open                     |
| `mapping(uint256 => mapping(bytes32 => mapping(address => uint256))) shareAtSnapshot` | per-user share at snapshot (lazy)              |
| `mapping(uint256 => mapping(bytes32 => mapping(address => bool))) snapshotted`  | finalization flag for above                            |
| `mapping(uint256 => mapping(bytes32 => uint256)) outstandingClaim`              | FIFO residual per (epoch, asset)                       |
| `mapping(bytes32 => uint256) oldestOpenEpoch`                                   | head pointer for the FIFO drain                        |
| `mapping(address => mapping(bytes32 => uint256)) claimRefilled`                 | per-(user, asset) CDT refilled cumulative              |
| `mapping(bytes32 => mapping(address => uint256)) seniorJoinedAtEpoch`           | join epoch — §5.3 new-entrant exclusion                |
| `uint256 seniorRefillEscrow`                                                    | CDT escrow funding payouts                             |
| `mapping(address => mapping(bytes32 => uint256)) lastClaimedEpoch`              | T-2 cursor (gas bound)                                 |
| `mapping(address => mapping(bytes32 => uint256)) lastMaterializedEpoch`         | T-3 cursor (gas bound)                                 |
| `mapping(uint256 => mapping(bytes32 => uint256)) _initialResidualAt`            | mirror of residual at epoch open                       |
| `mapping(address => mapping(bytes32 => mapping(uint256 => uint256))) _epochClaimPaid` | per-(user, asset, epoch) cumulative paid         |

**Immutables:**

- `IERC20 public immutable cdt` (`:L294`)
- `IERC20 public immutable pairedAsset` (`:L301`) — zero ⇒ swap disabled

**Swap / revenue accounting** (`:L317-L350`):

- `uint256 undistributedFees` — CDT pot drained by `distributeSwapFees`.
- `mapping(address => bool) swapAllowlist` — fee-exempt callers.
- `mapping(address => bool) deploymentVenue` — paired-asset outflow
  destinations.
- `uint256 deployedPairedAsset` — outstanding paired at venues.
- `uint256 pendingPairedRevenue` — paired-asset fees not yet converted.
- `uint256 unallocatedPairedRevenue` — exact native paired units received from
  RevenueDistributor and reserved from every ordinary paired outflow until a
  lender allocation policy is implemented.
- `uint256 cumulativeVolume` — all-time CDT-equivalent volume.
- `VolumeWindow volumeWindow` — current open window.
- `uint64 lastRateUpdate` — last `addToRateHistory` timestamp.
- `TransmuteSnapshot[] transmuteHistory` — capped at 200.
- `VolumeWindow[]    volumeHistory`     — capped at 365.
- `RateHistoryEntry[] rateHistory`       — capped at 365.

**Curator redemption binding and units**
(`contracts/Transmuter.sol:438-452,570,2113-2155`):

- `address public redemptionEngine` — resolved from the curator registry and
  stored only during the set-once `setCuratorRegistry` transition. A nonzero
  engine must have code and must report this Transmuter, the exact
  `pairedAsset`, its native decimals, and the same `pairedScale`.
- `uint8 public immutable pairedAssetDecimals` — paired token native decimals.
- `uint256 public immutable pairedScale` — canonical 18-decimal CDT units per
  native paired-token unit. The redemption route reports both native
  `pairedOut` and explicit canonical `canonicalServed`; neither side infers one
  unit domain from an unverified return value.

The Transmuter accepts paired assets with 0 through 18 decimals and caches the
canonical scale once. Focused regressions exercise 0, 6, 8, 12, 17, and 18
decimals across paired-only, CDT-only, and mixed vault exits; assets above 18
decimals fail construction (`test/TransmuterNativeExit.t.sol`). Exact exit is
deliberately fail-closed when a full canonical claim cannot be represented by
the available native paired atoms plus free CDT. A residual-claim policy for
that case remains an owner decision. Public paired-to-CDT swap fees still floor
in native paired units, so sub-native fee routing is a separate open decision.

**Affiliates** (`:L355-L360`):

- `mapping(address => AffiliateRecord[]) affiliates` — cap `AFFILIATE_LIMIT = 10`.
- `affiliatePaidCumulative` — **DELETED (SEV-3, 2026-08-10).** It tracked a
  phantom "affiliate payment" `enterVault` never actually made; the field
  and its `AffiliatePaid` event are gone. STEP 8 is registration-only now
  (see 2.1.x `enterVault`).

**Appreciation-points state (owner ruling 2026-08-20, "no dormant
flows"):**

- `mapping(address => mapping(bytes32 => mapping(bool => uint256))) public
  costBasis` (`:L290`) — per-(user, asset, junior) cost basis in the same
  value units as `TrancheState.total_staked`. Grown on every credit path,
  prorated out (floor) on every exit path; `realized = stake − basisOut`
  is the share-price appreciation given up at exit. See §3.3bis.
- `address public points` (`:L538`) — SET-ONCE PointsSystem wiring via
  `setPointsSystem` (`:L1972-1977`, owner-gated, `RegistryAlreadyWired` on
  re-point, same house sink convention as `setCuratorRegistry`, §9.1).
  While `points == 0`, exits skip appreciation-point awards but still
  track `costBasis` correctly (so wiring later back-fills nothing wrong —
  the accounting was live the whole time, only the award was dark).
  **POINTS ONLY — this wiring never moves funds.**

**Global senior tranche + paired decimals (PORT-ONLY, owner ruling 2026-09-27;
`docs/GLOBAL-SENIOR-TRANCHE-DESIGN.md`):**

- `bytes32 internal constant GLOBAL_SENIOR = MembraneConstants.GLOBAL_SENIOR_KEY`
  (`bytes32(type(uint256).max)`) — tranche key of the untranched position; lives in
  the ordinary `trancheStates[GLOBAL_SENIOR][false]` / `userTranches` /
  `seniorJoinedAtEpoch` / haircut-epoch maps. Unregistrable in Collateral.
- `uint256 internal constant GS_WEIGHT_HALF_LIFE = 30 days` — code constant.
- `mapping(bytes32 => GsWeight) _gsWeight`, `GsWeight _gsWeightTotal`
  (`struct GsWeight { uint192 w; uint64 period; }`) — decaying RevDist senior-revenue
  weight per asset / total; read as `w >> (t/HALF_LIFE − period)`. Sole writer
  `_recordGsWeight` (from `addRevenue` iff `msg.sender == config.revenue_distributor`).
- `mapping(uint256 => mapping(bytes32 => uint256)) _epochPaidTotal` — per-(epoch, key)
  refill paid out across all holders; clamps `claimRefill` (never > consumed).
- `uint256 public immutable pairedScale` — `10**(dec(CDT) − dec(paired))`; 1 when
  `paired == 0` or 18-dec. All tranche ledgers are in CDT units.

**Hard caps (port-immutable)** (`:L177-L193`):

```
AFFILIATE_LIMIT             = 10
TRANSMUTE_HISTORY_CAP       = 200
VOLUME_HISTORY_CAP          = 365
RATE_HISTORY_CAP            = 365
RATE_HISTORY_MIN_INTERVAL_S = 1 days
MAX_EPOCHS_PER_CALL         = 64
```

### 1.2 LtvDisco

**`Config public config`** (`LtvDisco.sol:L243`, struct `:L231-L241`):

| Field                              | Min / Cap                                | Mutator                                  |
|------------------------------------|------------------------------------------|------------------------------------------|
| `minimumDeposit`                   | 0                                        | `_applyConfigChange("disco.minimum_deposit")` |
| `unstakingPeriod`                  | `≥ MIN_UNSTAKING_PERIOD_S`              | `_applyConfigChange("disco.unstaking_period")` |
| `unstakeExecutionWindow`           | 0                                        | `_applyConfigChange("disco.unstake_execution_window")` |
| `ltvSwitchingPeriod`               | `≥ MIN_SWITCHING_PERIOD_S` (`= 7 days`)  | `_applyConfigChange("disco.ltv_switching_period")` |
| `ltvSwitchingExecutionWindow`      | 0                                        | `_applyConfigChange("disco.ltv_switch_exec_window")` |
| `managerFeeChangePeriod`           | `≥ MIN_SWITCHING_PERIOD_S`              | `_applyConfigChange("disco.mgr_fee_change_period")` — **retained but inert (no live reader) post-§6** |
| `managerFeeChangeExecutionWindow`  | 0                                        | `_applyConfigChange("disco.mgr_fee_exec_window")` — **retained but inert (no live reader) post-§6** |
| `affiliateFee`                     | `≤ MAX_AFFILIATE_FEE = 5%`              | `_applyConfigChange("disco.affiliate_fee")` |
| `maxManagementFee`                 | `≤ MAX_MANAGEMENT_FEE = 100%`            | `_applyConfigChange("disco.max_management_fee")` — **retained but inert (no live reader) post-§6** (still validated/settable, surfaced by `FrontendLens.discoConfig`, constructed across tests/deploy; no longer read by any live flow) |

The three `managerFee*` config fields above survive as INERT config only
(docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23 — the per-user
manager machinery is DELETED from the base organs; all per-user management
consolidates into wrapper-vault families). The `MAX_MANAGEMENT_FEE` constant
and `NotOwnerOrManager` error are likewise retained.

**Constants:**

```
AFFILIATE_LIMIT                     = 10           (per-user)
MAX_USER_DEPOSITS_PER_ASSET         = 100          (LTV-Mn-01 loop bound)
# MAX_MANAGED_DEPOSITS_PER_MANAGER  — DELETED (per-user manager machinery removed; see §6 ruling below)
UNSTAKE_COOLDOWN_S                  = 14 days
UNSTAKE_EXECUTION_WINDOW_S          =  2 days
LTV_SWITCHING_PERIOD_S              = 14 days
LTV_SWITCHING_EXECUTION_WINDOW_S    =  2 days
FEE_CHANGE_PERIOD_S                 = 14 days
FEE_CHANGE_WINDOW_S                 =  2 days
```

**Cross-organ wiring** (`:L252-L270`):

- `IERC20 immutable mbrn` — Disco's deposit token.
- `IERC20 immutable cdt`  — revenue + auction settlement.
- `address cdpContract`            — sole caller of `queueAuction`, `addBadDebt`.
- `address auctionContract`        — sole caller of `sendMBRNForSale`, `clearBadDebtFreeze`, `addDepositTokenRevenue`.
- `address acquisitionContract`    — sole caller of `acquisitionUnstake`, `depositOnBehalf`.
- `address revenueDistributor`     — sole caller of `addRevenue`, `addExcessYield`.
- `address emissionsVotingContract`   — optional oracle (LTVP-M-01).
- `address liquidationEngineContract` — optional oracle (LTVP-M-02); also the STEP BA-7 `setCollateralToken` self-wire target.
- `address pointsSystemContract`      — optional sink.
- `address collateralContract`        — sole caller of `markAssetsBootstrapped`.
- `address public liqQueueContract` — PORT-ONLY (autonomous adapter-wiring, AAW-R3; `LtvDisco.sol:422`). The LiqQueue this disco self-wires during autonomous onboarding (STEP BA-7 `addQueue` leg). Owner-set via `setLiqQueueContract` (`onlyOwner`, launch-window only — dies at renounce); zero ⇒ the queue leg of BA-7 is skipped. The LiqQueue must grant this disco reciprocally via `LiqQueue.setLtvDiscoContract`. See `specs/AUTONOMOUS_COLLATERAL.md` §12.
- `address public capVoteHook` — PORT-ONLY (R136, 2026-11-23). The supply-cap vote (`DiscoCapVoting`). SET-ONCE by the owner through `setCapVoteHook` (launch window; must be a contract). LtvDisco calls `IDiscoCapVoteHook(capVoteHook).onDepositChange(asset, key, owner)` after every change of a deposit's voting stake, slot or owner. Declared LAST in the contract so no earlier storage slot moves. Zero ⇒ no call.

**Cross-organ — Phase O.1.B genesis-asset votability flip:**

- **`markAssetsBootstrapped(bytes32[] assetsToMark) external`**
  (`LtvDisco.sol:2638`). Collateral-only. Flips each entry's
  `assetBootstrapped[asset]` bit and caches `decimals()` if not already
  cached. Idempotent — already-bootstrapped assets are silently
  skipped. Wired through `Collateral.markGenesisAssetsVotable(assets)`
  (`Collateral.sol:314`, owner-only pre-renounce) so the constructor-
  onboarded genesis basket can graduate to the route-voting +
  median-price path without an autonomous bootstrap deposit. Reverts
  `NotCollateral` on a non-Collateral caller. Reentrancy: intra-protocol
  callback gated by `msg.sender == collateralContract` (no
  `nonReentrant` — matches the established convention for cross-organ
  flips).

**Deposit / VT state** (`:L277-L339`):

| Slot                                                                        | Semantic                                                |
|-----------------------------------------------------------------------------|---------------------------------------------------------|
| `mapping(bytes32 => BackingDeposit) backingDeposits`                        | `keccak(asset, slot, user, depositId) → record`         |
| `mapping(address => mapping(bytes32 => bytes32[])) _userDepositKeys`        | per-(user, asset) deposit-key list                       |
| `mapping(address => mapping(bytes32 => mapping(bytes32 => bool))) _userDepositPresent` | presence map (O(1) membership)                |
| ~~`_managedDepositKeys` / `_managedDepositPresent` / `managerFee` / `pendingFeeChange` (+ `PendingFeeChange` struct)~~ | **DELETED** — per-user manager machinery removed (docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23 — all per-user management consolidates into wrapper-vault families) |
| `mapping(bytes32 => UnstakeRequest) unstakeRequests`                        | request lifecycle                                        |
| `mapping(uint256 => LowerLTVIntent) lowerLTVIntents`                        | intent ID → row                                          |
| `mapping(bytes32 => uint256) depositLTVIntent`                              | deposit-key → live intent ID (or 0)                      |
| `mapping(bytes32 => uint256) nextDepositId`                                 | per-asset deposit-id counter                             |
| `mapping(bytes32 => AssetAuction) assetAuction`                             | per-asset snapshot + freeze (BD §2.1)                    |
| ~~`mapping(bytes32 => uint256) depositLossIndex`~~                          | **[deprecated — DELETED by Q83]** replaced by the per-slot pools (`_slots`) |
| `mapping(bytes32 => uint256) assetTotalMbrn`                                | live MBRN total `== Σ_s _slots[a][s].mbrn` (D-INV-11)    |
| `mapping(bytes32 => uint256) comparativeSupplyOf`                           | mirror; consumed by Collateral.currentMaxLTV             |
| `mapping(bytes32 => uint256) excessYieldOf`                                 | accumulated CDT routed by RevDist via `addExcessYield`   |
| `mapping(bytes32 => uint256) revenuePoolOf`                                 | CUMULATIVE CDT booked (counter, Q83; claims use `revPerVt`) |
| `mapping(address => mapping(bytes32 => uint256)) revenueClaimedOf`          | CUMULATIVE gross CDT claimed per user (counter, Q83)     |
| `mapping(bytes32 => uint256) assetTotalVT`                                  | Σ live-epoch slot VT (NOT a stake measure after a slash) |
| ~~`mapping(bytes32 => uint256) lastVTRate`~~                                | **[deprecated — DELETED by Q83]** now `SlotPool.lastRate` per slot |
| `mapping(bytes32 => bytes32) assetOfDeposit`                                | depositKey → asset                                       |
| `mapping(bytes32 => AssetQueue) assetQueues`                                | LTVP-Major onboarding row                                |
| `mapping(address => AffiliateData[]) _affiliates`                           | cap = 10 per user                                        |
| `mapping(bytes32 => uint256) assetLtvSupplyFloor`                           | LTV-M-03 floor (raises `MIN_DISCO_LTV_SUPPLY`, never lowers) |
| ~~`mapping(address => mapping(bytes32 => uint256)) _userVtTotal`~~          | **[deprecated — DELETED by Q83]** stake is `_stakeOf` (Σ effective MBRN per deposit) |
| `mapping(bytes32 => mapping(uint256 => SlotPool)) _slots` (Q83)             | `(asset, slot)` pool `{mbrn, vt, revPerVt, lastRate, epoch}`; view `slotOf` |
| `mapping(bytes32 => uint256) slotBitmap` (Q83)                              | bit `s` ⇔ `_slots[a][s].mbrn > 0`                        |
| `mapping(bytes32 => uint256) ltvWeightedMbrn` (Q83)                         | `Σ_s s × _slots[a][s].mbrn` — the LTV numerator          |
| `mapping(bytes32 => DepositSlot) depositSlotOf` (Q83)                       | depositKey → `{slot, epoch}` (the live slot)             |
| `mapping(bytes32 => uint256) _depositRevSnap` (Q83)                         | depositKey → slot `revPerVt` at last settlement          |
| `mapping(bytes32 => uint256) depositPendingVt` (Q83)                        | depositKey → VT reserved by active unstake requests      |
| `mapping(bytes32 => mapping(uint256 => mapping(uint64 => uint256))) _epochEndRevPerVt` (Q83) | accumulator at the moment a slot epoch was wiped |
| `mapping(bytes32 => LtvTrack) _ltvTrack` (Q83)                              | rate-limited reading `{applied, checkpointAt, seeded}`; view `ltvTrackOf` |
| `mapping(bytes32 => uint256) completedUnstakePayout` (Q83)                  | requestKey → MBRN paid at completion (read by DiscoVault) |
| `uint256 private _unstakeRequestNonce` (R139)                               | counts every `requestUnstake`; part of the request key. Declared LAST in the contract so no earlier storage slot moves |

**Stream 1 / Phase O additions** (`LtvDisco.sol` near L2100-L2210):

| Slot | Semantic |
|---|---|
| `mapping(bytes32 => V3PoolSelector.Route[]) routes`                          | All proposed routes per asset (append-only) |
| `mapping(bytes32 => mapping(uint256 => mapping(address => uint256))) votes` | `votes[asset][routeIdx][voter] := weight` allocated by voter |
| `mapping(bytes32 => mapping(uint256 => uint256)) totalVotesByRoute`          | Aggregate votes per (asset, routeIdx) |
| `mapping(bytes32 => uint256[5]) activeRouteIndices`                          | Top-5 route indices by vote weight; recomputed on every vote |
| `mapping(bytes32 => uint8) _decimalsCache`                                   | Per-asset cached `decimals()` for `DecimalNormalizer` |
| `address public v3Factory`                                                   | Uniswap V3 factory address (set via `setStream1V3Factory`). Also arms the R4 atomic-oracle-push gate: production bootstrap iff `v3Factory != 0 ∧ oracleContract != 0`. |
| `address[] public quoteTokens`                                               | USDC/USDT/WETH candidate set for route enumeration |
| `uint256 public constant LQ_DEFAULT_MAX_PREMIUM = 30`                         | PORT-ONLY (AAW-R3; `LtvDisco.sol:2285`). STEP BA-7 default LiqQueue premium band — matches `DeployFullSystem.s.sol` `LQ_MAX_PREMIUM`. |
| `uint256 public constant LQ_DEFAULT_BID_THRESHOLD = 1e24`                     | PORT-ONLY (AAW-R3; `LtvDisco.sol:2286`). STEP BA-7 default LiqQueue bid threshold — matches `DeployFullSystem.s.sol` `LQ_BID_THRESHOLD`. |

### 1.3 RevenueDistributor

**`RevenueSplit public revenueSplit`** (`RevenueDistributor.sol:L130`,
struct `:L110-L115`)

```
struct RevenueSplit {
    uint256 disco_ratio;
    uint256 junior_ratio;
    uint256 senior_ratio;
    uint256 reserve_ratio;
}
inv_split_sums_to_one:  disco + junior + senior + reserve == DECIMAL_FRACTIONAL
inv_each_component:     ratio ≤ MAX_REVDIST_PERCENTAGE
```

Validated by `_validateSplit` at `:L804`. Mutator: `_applyConfigChange("revdist.split")`.

**State** (`:L123-L207`):

| Slot                                            | Semantic                                                  |
|-------------------------------------------------|-----------------------------------------------------------|
| `IERC20 immutable cdt`                          | CDT token                                                  |
| `uint256 reserveAccumulation`                   | reserve CDT — sole exit `absorbFromReserve`                |
| `uint256 seniorHaircutHeld`                     | analytics-only running total of consumed haircut refills   |
| `mapping(bytes32 => uint256) seniorHaircutHeldFor` | per-asset analytics counter                            |
| `uint64  lastDistributionTime`                  | window throttle anchor                                     |
| `view revenueDispersalWindowS()`                | window size — returns `MembraneConstants.REVENUE_DISPERSAL_WINDOW_S` (**7 days**). The storage slot + `setRevenueDispersalWindow` setter are deleted. Also the cadence at which open bad-debt holes are recapitalized. |
| `mapping(bytes32 => uint256) epochRevenueAccumulation` | per-asset accumulator drained by `distribute`        |
| `mapping(bytes32 => uint256) perAssetRevenueAttribution` | cumulative analytics                                |
| `bool badDebtActive`                            | CDP-only gate; while true `distribute` is no-op            |
| `address cdpContract`                           | sole caller of `absorbFromReserve`, `toggleBadDebtFulfillment` |
| `ITransmuterRefill transmuter`                  | refill priority + junior/senior credit target; SET-ONCE     |
| `IDiscoExcessYield discoExcessYield`            | disco route (approve+pull); SET-ONCE                        |
| `mapping(bytes32 => uint256) heldTransmuterJuniorFor` | junior CDT held for `asset` awaiting the Transmuter   |
| `mapping(bytes32 => uint256) heldTransmuterSeniorFor` | senior CDT (refill + remainder) held awaiting the Transmuter |
| `mapping(bytes32 => uint256) heldDiscoFor`      | disco-portion CDT held awaiting the Disco sink             |
| `bytes32[] _heldAssets`                         | enumerable held-asset set (deduped) — flush iteration domain |
| `mapping(address => bool) revenueSources`       | allowlist for `recordRevenue` (R-1)                        |
| `mapping(address => bool) transmuterOnlyRevenueSources` | separate allowlist for exact native paired revenue routed only to the Transmuter |
| `address immutable founderRevenueRecipient`     | PORT-ONLY founder skim target (the `FounderRevenue` sweep-vault contract); zero ⇒ skim disabled (`:L142`) |
| `uint64 immutable founderRevenueExpiry`         | skim auto-expiry = `Vesting.founderVestStart + FOUNDER_VEST_DURATION_S`; strict `<` gate (`:L148`) |
| `bool founderSkimOff`                           | PORT-ONLY toggle: set by `setFounderSkimOff(bool)`, callable only by `founderRevenueRecipient` (the founder acts through `FounderRevenue.setSkimOff`). While true no skim runs. The founder can turn it back on, never past `founderRevenueExpiry` (Q189, Q191) |

**Port divergence (founder revenue skim) — PORT-ONLY, no Rust analogue.**
The Rust contract's "promises" (`SetPromises`/`DistributePromises`) — the only
off-the-top carve in the source of truth — were NOT ported. The founder skim
occupies that vacant slot: while `block.timestamp < founderRevenueExpiry`,
**1% of the gross epoch amount** (`MembraneConstants.FOUNDER_REVENUE_RATIO`)
is carved in `distribute()` STEP D-2.5 (after the bad-debt gate + window
throttle AND after the global hole recap D-2.2, BEFORE the 4-way portion math)
via `MembraneMath.feeSplit` (Lean: `FeeSplit.fee_split_exact` — exact-complement
conservation), and pushed to `founderRevenueRecipient` in STEP D-5.5 (after the
CEI drain; PUSH not approve-pull — the vault is passive). NOTE the recap gate:
while any hole is open (`transmuter.totalOutstandingHole() > 0`) 100% of gross
recapitalizes first (D-2.2, PORT DIVERGENCE) so the founder skims from the
POST-recap remainder — the founder earns 0 while the protocol is underwater. The
remaining amount flows through the unchanged reserve/disco/junior/senior split; senior still absorbs
the 4-way dust (RDP-20); the held ledgers and `flushHeld` only ever see
post-skim amounts (no double skim). `Distributed.totalAmount` stays GROSS;
the additive `FounderRevenueSkimmed(asset, amount)` event records the carve.
Expiry semantics: strict `<`, so the skim is off the same second the founder
vest curve completes (`elapsed == duration` is fully vested — see
`03-auxiliary-economic.md` §3.7). Both immutables are constructor-set — the
deploy script's conformance gate asserts
`founderRevenueExpiry == vesting.founderVestStart() + FOUNDER_VEST_DURATION_S`.
Amount-level model + invariants: `quint/solidity_lift/founder_flows.qnt`
(`inv_founder_skim_conserved`, `inv_founder_skim_expired`,
`inv_founder_skim_bounded`, `inv_founder_skim_disabled`,
`inv_founder_skim_switched_off`).

**REMEDIATION (RevDist lender-pool cleanup).** The `lendingPool` storage,
`ILenderCountSource` interface, and `lendersFor(asset)` view are deleted.
Lenders are not a separate revenue destination in this port; the
disco-portion of every `distribute()` call routes unconditionally to the
wired `discoExcessYield` contract. The historical "spec divergence
(RDP-8)" block where the lender-share lingered in RevDist with no
on-chain claim path is also gone. `distribute()` is now a straight 4-way
split: junior / senior / disco / reserve.

**Port divergence (sub-sink wiring + held revenue) — docket #4.** The Rust
contract instantiates the whole organ graph atomically, so its revenue sinks
are never `address(0)` at runtime. The EVM port deploys organs **incrementally**
(`DeployLiquidationCore.s.sol` initializes RevDist with both sinks deferred to
`address(0)`), which creates a runtime window the Rust source never has: a
`distribute()` with an unwired sink. Two port-only mechanisms close it, with no
Rust analogue:

1. **Held-revenue ledgers.** A portion whose sink is unset — or wired but whose
   credit call reverts — is recorded in `heldTransmuter{Junior,Senior}For` /
   `heldDiscoFor` and the CDT **stays in this contract** (conservation: every
   nonzero held entry is physically backed). It is never pushed out to a
   `address(0)` and never left as untracked balance.
2. **SET-ONCE sink wiring + flush-on-wire.** `setTransmuter` /
   `setDiscoExcessYield` wire a deferred sink exactly once (re-pointing reverts
   `SinkAlreadyWired`, preserving the immutability the Stream-3.A one-shot
   `initialize` intended) and flush the held revenue to it. `flushHeld(asset)`
   is a permissionless retry crank. Senior flush keeps the haircut-refill FIFO
   priority of `BAD_DEBT_WATERFALL.md §5.2`.

The disco credit path also moves from the buggy transfer-then-call to
approve-then-pull — see §2.3.2 `_creditDisco`. This whole surface is governed by
the `RDP.port.*` rows in `SPEC_MAP.md` (Solidity port-parity), which make the
`check_drift` Solidity gate live for `RevenueDistributor.sol`.

### 1.4 Auction

**`Config public config`** (`Auction.sol:L178`, struct `:L160-L172`):

| Field                            | Range                                                  |
|----------------------------------|--------------------------------------------------------|
| `mbrnDenom`                      | `bytes32`                                              |
| `cdtDenom`                       | `bytes32`                                              |
| `desiredAsset`                   | `bytes32`                                              |
| `positionsContract`              | `address`                                              |
| `stakingContract`                | `address`                                              |
| `twapTimeframeM`                 | `[MIN_TWAP_TIMEFRAME_M, MAX_TWAP_TIMEFRAME_M] = [60, 480]` (unused in sale) |
| `initialDiscount`                | `[MIN_DISCOUNT_PCT, MAX_DISCOUNT_PCT] = [1e16, 1e17]`   |
| `discountIncreaseTimeframeS`     | `[MIN_TIMEFRAME_S, MAX_TIMEFRAME_S] = [10, 300]`       |
| `discountIncrease`               | `[MIN_DISCOUNT_INCREASE, MAX_DISCOUNT_INCREASE] = [1e16, 5e16]` |
| `sendToStakers`                  | `bool`                                                 |
| `delayWindowM`                   | minutes; delays discount curve onset                   |

**Constants** (`:L114-L127`):

```
MIN_DISCOUNT_PCT          = 1e16 (1%)
MAX_DISCOUNT_PCT          = 1e17 (10%)
MIN_DISCOUNT_INCREASE     = 1e16 (1%)
MAX_DISCOUNT_INCREASE     = 5e16 (5%)
MIN_TIMEFRAME_S           = 10
MAX_TIMEFRAME_S           = 300
MIN_TWAP_TIMEFRAME_M      = 60
MAX_TWAP_TIMEFRAME_M      = 480
MAX_BUY_RECURSION_DEPTH   = 3
DISCOUNT_CAP              = 99e16 (saturating 99%)
```

**State** (`:L181-L232`):

| Slot                                                                | Semantic                                              |
|---------------------------------------------------------------------|-------------------------------------------------------|
| `mapping(bytes32 => FeeAuction) feeAuctions`                        | per-denom fee auction                                  |
| `MBRNSale mbrnSale`                                                 | singleton sale                                         |
| `bool mbrnSaleActive`                                               | `Option[MBRNSale]` discriminator                       |
| `bytes32[] saleAssets`                                              | per-sale asset list                                    |
| `mapping(bytes32 => AssetBadDebtAllocation) saleAlloc`              | per-asset allocation                                   |
| `mapping(bytes32 => bool) saleAssetActive`                          | active flag (vs. removed)                              |
| `ICdpShortfallHandler cdpShortfallHandler`                          | step-3 re-entry (BD §2.3)                              |
| `ILtvDiscoMbrnSink ltvDiscoSink`                                    | MBRN payout + freeze-lift sink                         |
| `IRevDistRevenueRouter revenueRouter`                               | swapForFee proceeds router (AUC-D-01)                  |
| `IDebtBurnSite debtBurnSite`                                        | applied-CDT burn site (A-D-09)                         |
| `IERC20 immutable cdt`                                              | CDT token                                              |
| `address ltvDiscoContract`                                          | sole caller of `startMBRNSale`                         |
| `mapping(bytes32 => IERC20) feeAssetToken`                          | per-denom ERC-20 registry (AUC-C-01)                   |

---

## 2. Entry points (per contract)

We enumerate every external function. Format per entry: **`name`** (file:line)
— **Auth** | **Preconditions** | **State writes** | **External calls**
| **Events** | **Postconditions** | **Failure modes**.

### 2.1 Transmuter — externals (17 callable + 9 view + 7 admin)

#### 2.1.1 `absorbFromJunior(bytes32 asset, uint256 amount) → uint256 absorbed` (`:L541`)

- **Auth:** `onlyCdp` (`config.cdp_contract`).
- **Preconditions:** none beyond auth.
- **State writes:**
  ```
  let j := trancheStates[asset][true]
  absorbed := min(amount, j.total_staked)
  j.total_staked            -= absorbed
  totalTrancheStaked        -= absorbed
  trancheRateAssurance[asset][true] := { pre_vts = j.vts, pre_ts = j.total_staked }    // post-mutation
  ```
- **External calls:** none.
- **Events:** `JuniorAbsorbed(asset, amount, absorbed)`.
- **Postcondition:** `_assertRateNonDecreasing` is vacuously true (snapshot
  is taken **after** mutation; T-9 design).
- **Failure modes:** `nonReentrant` only; cannot revert from auth (CDP-only).

#### 2.1.2 `absorbFromSenior(bytes32 asset, uint256 amount) → (absorbed, residual)` (`:L570`)

- **Auth:** `onlyCdp`.
- **Senior layer (2026-09-27):** delegates to `_absorbSeniorLayer(asset, amount)`,
  shared with `assignBadDebt`. `E := _gsExposure(asset)` (global senior notional:
  `min(G, G·w_a/W)`, 0 if onboarding / no weight / Collateral read fails),
  `C := s.total_staked + E`. `amount ≥ C` ⇒ explicit loses `s`, GS loses `E`,
  `residual = amount − C`; else GS loses `⌊amount·E/C⌋`, explicit the rest. Residual
  split `rGs = ⌊residual·E/C⌋`: explicit part (if `> 0` or `E = 0`) opens
  `(asset, epoch)`, `rGs > 0` opens `(GLOBAL_SENIOR, epoch')`. With `E = 0`
  bit-identical to the legacy body below. MUST NOT revert (H5 try/catch caller;
  `handleAuctionShortfall` and LE `assignBadDebt` call bare).
- **State writes:** as junior; additionally on `residual > 0`:
  ```
  vts := trancheStates[asset][false].vault_token_supply     // captured before slash; vts is NEVER mutated in slash
  _openHaircutEpoch(asset, residual, vts):
      newEpoch := ++epochId[asset]
      snapshotShares[newEpoch][asset]      := vts
      outstandingClaim[newEpoch][asset]    := residual
      _initialResidualAt[newEpoch][asset]  := residual
      if oldestOpenEpoch[asset] == 0: oldestOpenEpoch[asset] := newEpoch
      emit SeniorHaircutOpened(asset, newEpoch, residual, vts)
  ```
- **Events:** `SeniorAbsorbed(asset, amount, absorbed, residual)`, optional
  `SeniorHaircutOpened`.
- **Postcondition:** BAD_DEBT_WATERFALL §5.1 — open haircut iff `residual > 0`.
- **Failure modes:** `nonReentrant`.

#### 2.1.3 `assignBadDebt(bytes32 asset, uint256 amount)` (`:L609`)

Legacy combined junior+senior cascade. Mirrors Rust `:827-894`. Per
P-8 the Rust version permitted any caller; the port enforces
`onlyCdp`. Internal logic identical to chained
`absorbFromJunior(amount) ; absorbFromSenior(residual)` — since 2026-09-27 the senior
leg literally IS `_absorbSeniorLayer`, so the LE `transmuterAssign` sink and the Cdp
cascade apply the same global-senior split.

#### 2.1.4 `refillSeniorClaim(bytes32 asset, uint256 seniorPortion) → uint256 consumed` (`:L649`)

- **Auth:** `onlyRevenueDistributor`.
- **Precondition:** `seniorPortion > 0` (else returns `0` without mutation).
- **State writes:**
  ```
  remaining := seniorPortion ; consumed := 0
  loop:
      e := oldestOpenEpoch[asset]
      if e == 0: break
      outstanding := outstandingClaim[e][asset]
      if outstanding == 0: _advanceOldestEpoch(asset, e); continue
      take := min(remaining, outstanding)
      outstandingClaim[e][asset] -= take
      remaining                  -= take
      consumed                   += take
      emit SeniorClaimRefilled(asset, e, take, outstanding - take)
      if outstandingClaim[e][asset] == 0: _advanceOldestEpoch(asset, e)
  // STEP 2 (CEI fix T-5): pull AFTER state-mutation
  if consumed > 0:
      cdt.safeTransferFrom(msg.sender, this, consumed)
      seniorRefillEscrow += consumed
  ```
- **External calls:** `cdt.safeTransferFrom` (post state-update; T-5 fix).
- **Events:** `SeniorClaimRefilled` per epoch consumed.
- **Postconditions:** `consumed ≤ seniorPortion`; FIFO order
  `oldestOpenEpoch` monotone non-decreasing.

#### 2.1.5 `claimRefill(bytes32 asset) → uint256 paid` (`:L697`)

- **Auth:** anyone (`msg.sender` is the claimant).
- **Preconditions:** `start := lastClaimedEpoch[user][asset]+1 ≤ epochId[asset]`
  (else returns 0).
- **State writes (per visited epoch `e`):**
  ```
  totalShares := snapshotShares[e][asset]
  if totalShares == 0: continue
  joined := seniorJoinedAtEpoch[asset][user]
  if joined != 0 ∧ joined > e: continue       // §5.3 exclusion

  userShare := snapshotted[e][asset][user] ? shareAtSnapshot[e][asset][user]
                                            : userTranches[user][asset][false]
  shareAtSnapshot[e][asset][user] := userShare
  snapshotted[e][asset][user]     := true

  consumedSoFar := _initialResidualAt[e][asset] − outstandingClaim[e][asset]
  entitlement    := consumedSoFar × userShare / totalShares
  alreadyPaid    := _epochClaimPaid[user][asset][e]
  if entitlement > alreadyPaid:
      delta := entitlement − alreadyPaid
      delta := min(delta, consumedSoFar − _epochPaidTotal[e][asset])   // 2026-09-27 clamp
      _epochPaidTotal[e][asset]        += delta
      _epochClaimPaid[user][asset][e]  := alreadyPaid + delta
      owed += delta
  ```
  The lazy `userTranches` read is sound only because every senior share MINT
  (`enterVault` via `_creditTranche`, `requestTrancheUpdate` add leg) first calls
  `_materializeBeforeMint` (REMEDIATION 2026-09-27: a top-up after a haircut was
  counted in the refill and drained other claims' escrow). Works unchanged for
  `asset == GLOBAL_SENIOR`.
  Cursor advance: `lastClaimedEpoch[user][asset]` advances to `end` if we
  walked through the latest epoch with **no open** epochs in the range;
  otherwise to the most recent fully-closed epoch (so future calls revisit
  open epochs to harvest partial-refill deltas).
- **External calls:** `cdt.safeTransfer(user, owed)` after state-update.
- **Events:** `SeniorClaimDrained(user, asset, owed)`.
- **Loop bound:** `MAX_EPOCHS_PER_CALL = 64` (T-2 fix).

#### 2.1.6 `acquisitionDepositTotal() → uint256` (`:L794`, view)

Returns `acquisitionDepositTotalValue`. Consumed by Acquisition's
`_assertAcquisitionRateAssurance`.

#### 2.1.7 `enterVault(recipient, fundsCdt, fundsPaired, trancheAssets[], trancheJunior[], trancheAmounts[], affiliate)` (`:L844`)

- **Auth:** anyone.
- **Preconditions:**
  ```
  funds := fundsCdt + fundsPaired × pairedScale      // CDT units (G1, 2026-09-27)
  funds > 0
  arrays equal-length
  ∀i: ICollateral(config.collateral_contract).isValidCollateral(trancheAssets[i])    // P-20
  trancheAssets.length > 0 ⇒ Σ trancheAmounts[i] == funds                             // sum-match
  fundsPaired > 0 ⇒ pairedAsset != address(0)
  ```
- **Untranched (2026-09-27):** all three arrays EMPTY ⇒ one entry
  `(GLOBAL_SENIOR, junior=false, funds)`; bootstrap/validity/sum loops are vacuous.
  Cap (4b) and alignment (4c) gates apply unchanged. Per entry the body is
  `_creditTranche` (rate snapshot → `_materializeBeforeMint` for senior → mint →
  rate assert).
- **State writes:** for each `i`:
  ```
  ts := trancheStates[trancheAssets[i]][trancheJunior[i]]
  if ts.vault_token_supply == 0:
      newShares := trancheAmounts[i]                       // fresh tranche, 1:1
  else:
      den := ts.total_staked + D                            // D = tithe debt (0 unwired)
      if den × 1e9 < ts.vault_token_supply:                 // R40: wiped or dust price
          revert TrancheWiped(a, j)
      newShares := trancheAmounts[i] × ts.vault_token_supply / den
  if newShares == 0 ∧ trancheAmounts[i] != 0: revert ZeroSharesMinted   // R40
  ts.total_staked            += trancheAmounts[i]
  ts.vault_token_supply      += newShares
  totalTrancheStaked         += trancheAmounts[i]
  userTranches[effRec][a][j] += newShares
  costBasis[effRec][a][j]    += trancheAmounts[i]   // §3.3bis — appreciation-points basis
  if ¬trancheJunior[i] ∧ seniorJoinedAtEpoch[a][effRec] == 0:
      seniorJoinedAtEpoch[a][effRec] := epochId[a] + 1
  ```
  Acquisition branch: `effRec == config.acquisition_contract` →
  `acquisitionDepositTotalValue += funds`. Otherwise
  `userPrincipalBase[effRec] += funds`.
- **External calls:** `Tokenfactory.pull(cdt, msg.sender, this, fundsCdt)` and
  `Tokenfactory.pull(pairedAsset, msg.sender, this, fundsPaired)` AFTER the
  sum-match guard (T-7 CEI).
- **Events:** `EnteredVault(sender, effRec, fundsCdt, fundsPaired, affiliate)`,
  optional `AffiliateRegistered`. (SEV-3: the `AffiliatePaid` event was
  DELETED — STEP 8 registers the affiliate but pays nothing, so emitting a
  payment event was dishonest.) **Still true after 2026-08-20**: a
  registered `enterVault` affiliate is compensated only at the
  depositor's EXIT, and only in POINTS, via `_realizeAppreciation`
  (§3.3bis) — `enterVault` itself moves no affiliate funds, by design
  (see the `costBasis` credit above, which is what makes that later
  realization possible).
- **Postcondition:** `_assertRateNonDecreasing` per touched tranche.
- **P-19 alignment gate (STEP 4c):** when `compositionLeeway > 0 ∧
  (totalTrancheStaked > 0 ∨ acquisitionDepositTotalValue > 0)`, the
  deposit must keep the on-hand CDT ratio within leeway of the effective
  target or move toward it (`_ensureDepositAlignment`, see the
  `cdtTargetRatio` storage entry in §2.1.1). Applies to acquisition-path
  deposits too (Rust parity).
- **CDT deposit limit (STEP 4b) [Q26-HOLD2, Q295]:** `lenderCdtNet + fundsCdt ≤
  cap × min(pairedSideTotal + fundsPaired, CDT totalSupply)`. `lenderCdtNet` is
  CDT that lenders deposited less CDT that lenders took out (exit or liquidation
  draw). An exit paid in USDC does not lower it, so an in-and-out loop cannot
  reopen the limit. The supply term stops a flash loan of USDC from lifting it.
  A cap of 0 and an unreadable cap admit no CDT. Only the acquisition path is
  exempt. View: `cdtDepositRoom()`. A curator recall does not lower it.
- **Failure modes:** `ZeroAmount`, `WindowMalformed`, `InvalidSwapFunds`,
  `InvalidCollateralAsset`, `AffiliateLimit`,
  `DepositMisaligned(newRatio, target, leeway)`, `CapExceeded`.

#### 2.1.8 `exitVault(effectiveUser, recipient, trancheAssets[], trancheJunior[], vtAmounts[])` (`:L984`)

> **2026-09-27:** the payout is computed in CDT units — `pairedVal = pairedBal ×
> pairedScale`, `available = cdtFree + pairedVal` (shortfall guard), and the paired
> leg sends `⌊(stake − cdtOut)/pairedScale⌋` base units (dust stays in the pool).
> A global-senior exit is `exitVault(u, r, [GLOBAL_SENIOR], [false], [vt], how)`:
> never intent-gated or onboarding-locked (the key is unregistered, so
> `isAssetInOnboarding` is false).

- **Auth:** `msg.sender ∈ {effectiveUser, this, acquisition_contract, cdp_contract}`.
- ~~**Manager-binding guard**~~ — **DELETED** (docs/CURATOR-INCENTIVE-ALIGNMENT.md
  §6, RULED 2026-08-23 — per-user manager machinery removed from the base organs;
  all per-user management consolidates into wrapper-vault families). The former
  guard rejecting a manager-delegate exit of user balance no longer exists.
- **Preconditions** (non-acquisition, non-CDP path):
  ```
  ∀i: _requireExitPermitted(effectiveUser, asset[i], junior[i], vtAmounts[i])
      ⇔ asset is not in onboarding window  ∨  exit gate satisfied
  ∀i: _requireIntentCovered(effectiveUser, asset[i], junior[i], vtAmounts[i])
      ⇔ intentBudget[user][kind][asset][side] ≥ vtAmounts[i]
        (junior or senior-during-onboarding only)
  ```
- **State writes (per `i`):**
  ```
  userBal := userTranches[user][a][j]
  vtAmounts[i] > userBal ⇒ revert InsufficientShares                      // no burns exist; raw balance is authoritative
  // Tithe-ledger quote (§3.3ter): rho = (T + D)/S; sacrificers are
  // debited their outstanding tithe d pro-rata. Ledger unwired ⇒ the
  // legacy gross-rate branch below, bit-identical.
  (stake, ptsFlush, wasSac) := ledger.onExit(user, a, j, vtAmounts[i], T, S)
                               // wired: stake = vt·(T+D)/S − ceil(d·part), capped ≤ T
  stake   := vtAmounts[i] × ts.total_staked / ts.vault_token_supply       // UNWIRED legacy branch (round down)
  userTranches[user][a][j] := userBal − vtAmounts[i]
  ts.vault_token_supply    -= vtAmounts[i]
  ts.total_staked          -= stake
  totalTrancheStaked       -= stake
  _realizeAppreciation(user, a, j, vtAmounts[i], userBal, stake, wasSac)    // §3.3bis, POINTS ONLY; award skipped for active sacrificers

  if ¬j ∧ userTranches[user][a][false] == 0:                              // T-10
      delete seniorJoinedAtEpoch[a][user]

  if ¬isAcquisition:                                                       // T-13
      userPrincipalBase[user] := max(0, userPrincipalBase[user] − stake)
  ```
- **External calls:** `Tokenfactory.send(cdt, rcpt, stake)` per entry.
  Senior path: `_materializeSeniorSnapshots(user, asset)` first (T-3).
  `_realizeAppreciation` best-effort calls `PointsSystem.awardLenderRevenue`
  / `awardAffiliateFee` (§3.3bis) — never funds, never blocks the exit.
- **Events:** `ExitedVault(sender, effectiveUser, recipient, stake)` per entry.
- **Postcondition:** `_assertRateNonDecreasing` per tranche.
- **Failure modes:** `WindowMalformed`, `NotIntentOwner`, `AssetInOnboarding`,
  `IntentNotCovered`, `InsufficientShares`.

#### 2.1.9 `transmute(bool cdtIn, uint256 amount, address recipient) → (received, fee)` (`:L1124`)

> **2026-09-27 (G1):** STEP 4 converts across decimals —
> `received = cdtIn ? effectiveOffered / pairedScale : effectiveOffered × pairedScale`,
> reverting `InvalidSwapFunds` when `received == 0`. Fee, STEP 2b LP floor and
> `deployedPairedAsset` stay in the offered / paired denomination.

- **Auth:** anyone for `paired → CDT`; `cdtIn = true` restricted to
  `this`/`cdp_contract`.
- **Preconditions:** `amount > 0`, `pairedAsset != 0`.
- **Fee:** `usage_fee` applied unless `swapAllowlist[msg.sender] ∨
  msg.sender == cdp_contract ∨ msg.sender == this`. Non-allowlisted
  caller: `0 < usage_fee < 1e18` else revert; `fee = amount × usage_fee / 1e18`;
  `effectiveOffered = amount − fee`.
- **Swap math:** `received = effectiveOffered` (1:1).
- **Available-CDT bound (P-19 full fix, 2026-07-02 — escrow-only; tranche
  capital is the swap inventory by design):**
  ```
  cdtBal      := cdt.balanceOf(this)
  reserved    := seniorRefillEscrow          // ONLY earmarked CDT
  cdtAvail    := max(0, cdtBal − reserved)
  // paired→CDT requires cdtAvail ≥ received
  // cdtIn=true   requires pairedAsset.balanceOf(this) ≥ received
  ```
  Additional paired→CDT bound: the USDC LP floor (STEP 2b,
  `cumulativePairedSwappedIn + effectiveOffered ≤ cumulativePairedDeposited`).
  Accepted residual (design property): tranche LPs bear paired-asset depeg
  on swapped-in flow, bounded by the LP floor, compensated by `usage_fee`.
- **State writes:**
  ```
  // STEP 5: send received side
  // STEP 6 (deployment-venue):
  if deploymentVenue[msg.sender]:
      cdtIn  ⇒ deployedPairedAsset += received
      ¬cdtIn ⇒ deployedPairedAsset := max(0, deployedPairedAsset − amount)
  // STEP 7: history + window
  _appendTransmuteSnapshot(cdtIn, amount, received)
  _applyVolumeUpdate(...)
  // STEP 8: fee distribution per send_swap_fee
  _distributeFeeFromSwap(cdtIn, fee)
  ```
- **External calls:** ERC-20 pull + send (Translation Rule 1); optional
  fee transfer to `config.revenue_distributor`.
- **Events:** `Transmuted(sender, rcpt, cdtIn, amount, received, fee)`,
  optionally `SwapFeesRouted`.
- **Failure modes:** `InvalidSwapFunds`, `CdtToPairedRestricted`,
  `UsageFeeZero`, `UsageFeeBlocks`, `InsufficientPairedBalance`.

#### 2.1.10 `distributeSwapFees(bytes32[] assets, bool[] juniors)` (`:L1258`)

- **Auth:** anyone (permissionless).
- **Preconditions:** equal-length arrays.
- **State writes (per `i`):** a tranche with `total_staked == 0` OR
  `vault_token_supply == 0` is skipped (R40 review F1: no yield into a
  share-less tranche; its share stays in `undistributedFees`).
  ```
  if i < last:  share := undistributedFees × ts.total_staked / totalTrancheStaked
  else:         share := undistributedFees − distributed           // last absorbs rounding
  ts.total_staked      += share
  totalTrancheStaked   += share
  distributed          += share
  ```
  After loop: `undistributedFees := 0`.
- **Events:** `RevenueAdded(asset, junior, share)` per entry,
  `SwapFeesDistributed(distributed, remaining)`.
- **Failure modes:** `WindowMalformed`.

#### 2.1.11 `addRevenue(bytes32 asset, bool junior, uint256 amount)` (`:L1311`)

Anyone-callable rate-rise mechanism. Pulls CDT, bumps `ts.total_staked`,
which **raises** the per-share rate. Requires `_requireValidCollateralAsset`
(P-20) — so `GLOBAL_SENIOR` is rejected as a direct target.
**Senior split (2026-09-27):** for `junior == false`, first
`_recordGsWeight(asset, amount)` iff `msg.sender == config.revenue_distributor`, then
`gsCut := ⌊amount·E/(s+E)⌋` with `E = _gsExposure(asset)` is credited to
`(GLOBAL_SENIOR, false)` and the rest to `(asset, false)` (each via `_creditYield`:
snapshot, tithe `onYield`, bump, `RevenueAdded`, rate assert).
**R40 review F1/F1b/F6 (2026-10-13):** when the receiving tranche has no shares
(`vault_token_supply == 0`), `_creditYield` calls `_poolOrphanStake`: the
amount, plus any stake still booked on that tranche, moves to
`undistributedFees` (`total_staked := 0`, `totalTrancheStaked` debited by the
orphan, event `OrphanStakePooled`), and nothing else runs (no snapshot, no
tithe hook, no `RevenueAdded`). Yield there has no owner. Booked as stake, the
next mint or tranche move took it whole (a 10 CDT move came out worth 1,010 CDT
in the review PoC). Refused, the RevenueDistributor held it until a 1-wei
holder flushed it to themselves (F1b), and orphan dust in the global senior
reverted the asset's whole senior credit (F6). `distributeSwapFees` then
spreads the pot over the tranches that have holders.

#### 2.1.11b `globalSeniorExposure(bytes32 asset) → uint256` (view, 2026-09-27)

Returns `_gsExposure(asset)` — the global senior notional `E` used by both splits.

#### 2.1.12 `repayUserDebt(uint256 positionId, bytes32 asset, bool junior, uint256 cdtAmount)` (`:L1365`)

REMEDIATION (P-3). With the tithe ledger wired, the share burn is sized
by `ledger.onDrawShares` (§3.3ter): `sharesToBurn = ceil(cdtAmount /
rho_net)` where `rho_net` is the caller's per-share claim net of their
tithe debt; a `cdtAmount` above the net claim reverts
`RepayExceedsUserStake(cdtAmount, netClaim)`. Unwired ⇒ legacy
`ceil(cdtAmount·S/T)`, bit-identical. Then burns the shares from
`userTranches`, calls `ICdpRepay.repay(positionId, msg.sender,
cdtAmount, asset)`, forwards any CDP refund back to the user. T-3 +
T-10 + T-13 side-effects preserved. Bypasses the intent gate explicitly
(Rust parity). Also calls `_realizeAppreciation` on the burned shares
(§3.3bis) — the repaid stake is treated as an exit for
appreciation-points purposes, same POINTS ONLY best-effort rule as
`exitVault` (award skipped for active sacrificers, §3.3ter dedup).

#### 2.1.13 `transferDepositOwnership(fromUser, toUser, asset, junior, vtAmount)` (`:L1510`)

REMEDIATION (P-6). `msg.sender == fromUser`. Pure share transfer; rate
preserved by construction (supply + stake unchanged). **Senior-side
epoch inheritance (critical):**

```
senderJoin   := seniorJoinedAtEpoch[asset][fromUser]
receiverJoin := seniorJoinedAtEpoch[asset][toUser]
if receiverJoin == 0:                       // brand-new senior position
    seniorJoinedAtEpoch[asset][toUser] := senderJoin              // verbatim inherit
elif senderJoin != 0 ∧ senderJoin < receiverJoin:                 // pessimistic
    seniorJoinedAtEpoch[asset][toUser] := senderJoin
// If sender fully exits senior:
if userTranches[fromUser][asset][false] == 0:
    delete seniorJoinedAtEpoch[asset][fromUser]
```

Without this rule, BAD_DEBT_WATERFALL §5.3 ("new entrants excluded")
would be evaded by laundering shares through a fresh address.

**Cost basis follows the transferred shares** (proportional to
`vtAmount / fromBal`, floored): `costBasis[fromUser][a][j] -=
basisMoved; costBasis[toUser][a][j] += basisMoved`. No realization
here — a transfer is not an exit, so no points award fires (§3.3bis).
**Tithe debt ALSO follows the shares** (§3.3ter): `ledger.onTransfer`
touches both parties (materialize + points flush) and moves
`d·vtAmount/fromBal` (floored — the sender retains the dust) to the
receiver; `D` and rho are untouched by the transfer.

#### 2.1.14 `requestTrancheUpdate(fromAsset, fromJunior, toAsset, toJunior, vt) → id` + `executeSwitch(id)` (R40 fix, 2026-10-13)

The legacy instant, by-count, multi-leg reshuffle is DELETED (board R40,
"zombie senior shares"). It moved `vt` shares between tranches with no
`total_staked`: into an empty or wiped senior tranche the rate check returned
early, and the next senior `enterVault` minted 1:1 into the planted supply
(PoC: 1 CDT of cheap junior shares took 998 CDT of a 1,000 CDT deposit).
Owner rulings 2026-10-13: every tranche or slot move, in either direction,
waits the unstaking period; safety over liveness.

- **Request (`requestTrancheUpdate`, self-keyed):** reverts `ZeroAmount` on
  `vt == 0`, `WindowMalformed` when source == target, `InsufficientShares`
  when `vt > userTranches[msg.sender][from]`. Files a `TrancheMove` switching
  intent (`_fileIntent`, the same store as `requestSwitch`): `unlock =
  now + switching_period` (>= `MIN_SWITCHING_PERIOD_S` = 7 days, the junior
  exit's delay), `expire = unlock + switching_execution_window`. Nothing moves.
  `requestSwitch(TrancheMove, …)` reverts `UnknownIntentKind` — the typed
  entrypoint is the only filer.
- **Apply (`executeSwitch`, kind `TrancheMove`):** after the usual
  ready/expiry checks and intent deletion, reverts `NotIntentOwner` unless
  `msg.sender == i.user` (the value moves now, so only the owner picks the
  moment — as `exitVault` does for an exit intent). Then
  `_applyTrancheMove`:
  ```
  gates: _requireValidCollateralAsset + _requireWithdrawAllowed on BOTH assets
  snapshot(from); value = _burnShares(user, from, vt)   // the exitVault price
  if value == 0: revert ZeroAmount                        // wiped source: exit it
  assertRateNonDecreasing(from)
  _creditTranche(user, to, value)                          // the enterVault mint
  emit TrancheMoved(user, from…, to…, vt, value)
  ```
  `_burnShares` is the share-burn core extracted verbatim from `exitVault`:
  balance check, senior snapshot materialization, `rho = (T + D)/S` pricing
  via `ledger.onExit` (a sacrificer's tithe debt is settled pro-rata exactly
  as on an exit — the old `SacrificeDebtOutstanding` gate is gone), the
  supply/stake/`totalTrancheStaked` debit, `_realizeAppreciation` (realized
  appreciation becomes points; basis restarts at `value` on the target), T-10
  join-epoch reset. `_creditTranche` refuses a wiped target (`TrancheWiped`)
  and a zero-share mint (`ZeroSharesMinted`), pins pre-mint refill snapshots,
  and stamps the senior join epoch. Principal base and the LP-composition
  tallies are net unchanged and not touched.
- **Postcondition (I1):** every other holder's claim on every tranche is
  unchanged up to mint/burn rounding, which only ever favours them; the mover
  never gains. `Σ T == totalTrancheStaked` is preserved.
- **PORT DIVERGENCE:** the Quint `RequestTrancheUpdate` (transmuter.qnt:953)
  is the instant by-count reshuffle — the defect. Rust `new-age-cdp` has no
  tranche move at all (a move there is `ExitVault` + `EnterVault` by value,
  no gate). Recorded in `audit/artifacts-2026-07/03-KNOWN-BY-DESIGN.md`.

#### 2.1.15 Manager subsystem — DELETED

**DELETED** (docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23 —
all per-user management consolidates into wrapper-vault families; the
per-user manager machinery is DELETED from the base organs). The former
entrypoints `setTransmuterManager`, `requestManagerFeeChange`,
`executeManagerFeeChange`, `cancelManagerFeeChange`,
`clearTransmuterManagerFee` and the `ManagerFeeChangeRequested/Changed/Cancelled`
events are all removed. **No-dormant-flows resolution:** the deleted
`transmuterManagerFee` was a DEAD fee — declared but NEVER charged on any
path — so its removal also RESOLVES the standing no-dormant-flows violation.

#### 2.1.16 Switching intents (`:L1792-L1859`)

```
requestSwitch(kind, data) → id
executeSwitch(id)
cancelSwitch(id)
pruneExpiredIntent(id)             — idempotent missing per T-11
```

`executeSwitch` SETS `intentBudget[user][kind][asset][side]` to what the
seat's `ExitRight` still covers (R25, see 2.1.x "intentBudget" above), per
`_decodeIntentPayload`:

| Kind                  | Payload `(asset, vt_amount, [recipient])` | Side |
|-----------------------|-------------------------------------------|------|
| `JuniorExit`          | `(asset, vt_amount, recipient)`           | `true`  |
| `SeniorOnboardingExit`| `(asset, vt_amount, recipient)`           | `false` |

[R25, Q93] `requestSwitch` accepts ONLY these two kinds. `JuniorToSenior`
and `RemoveAsset` revert `UnknownIntentKind`: nothing ever read the budget
they credited. `cancelSwitch` and `pruneExpiredIntent` free the seat.
| `RemoveAsset`         | `(asset, recipient)`; `vt_amount=0` (port narrow) | `false` |

#### 2.1.17 Admin (`:L1866-L1957`)

```
updateOperationalConfig(...)        — owner; B-fields with caps.
setSwapAllowlisted(who, allowed)    — owner.
setDeploymentVenue(venue, isVenue)  — owner.
setAffiliate(affiliate)             — caller-self.
addToRateHistory()                  — rate-limited 1 day.
updateVolumeWindow()                — permissionless.
_applyConfigChange(field, newValue) — timelocked Cat-A.
setCuratorRegistry(registry)        — owner, SET-ONCE (§9.1).
setPointsSystem(points_)            — owner, SET-ONCE (`:L1972-1977`,
                                       `RegistryAlreadyWired` on re-point;
                                       gates appreciation-point awards, §3.3bis).
```

#### 2.1.18 `redeemTrancheShares(asset, junior, vtAmount, recipient, minPairedOut, maxVaults) → (pairedOut, sharesBurned, canonicalServed)`

PORT-ONLY share-authorized exit
(`contracts/Transmuter.sol:2389-2527`). Wallet CDT is never redemption
authority: the caller must own the requested internal `userTranches` shares and
pass the same onboarding/intent rules as `exitVault`. The Transmuter fronts at
most the caller's proportional net claim from escrow-free on-hand CDT, approves
only the set-once bound RedemptionEngine, and accepts its explicit tuple:

```
(pairedOutNative, canonicalServed, unusedCdt)
canonicalServed <= routeAmount
unusedCdt == routeAmount - canonicalServed
canonicalServed == pairedOutNative * pairedScale
postCdtBalance >= preCdtBalance - canonicalServed
```

Only `canonicalServed` closes vault exposure and reduces tranche stake,
principal base, and the ceil-rounded internal share amount. A partial fill
therefore preserves the unserved shares and their remaining exit intent; zero
service burns nothing. The inequality above permits unsolicited CDT donations
without treating them as service; any balance decrease beyond
`canonicalServed` still reverts. Likewise, the Engine requires the paired
balance increase to cover each vault's reported native service, while surplus
paired donations remain outside service, exposure, and share-burn accounting.
A malformed return tuple, missing paired settlement,
recipient-transfer failure, `minPairedOut` failure, or exposure-sync failure
reverts the entire route, including share, token, Engine cursor, and exposure
state (`test/TransmuterShareRedemption.t.sol:386-421,483-596`). The public
Engine entrypoint separately rejects direct wallet calls
(`test/TransmuterShareRedemption.t.sol:303-309`).

#### 2.1.19 `acceptPairedRevenue(uint256 amount)`

Only the wired RevenueDistributor may call this custody entrypoint. It pulls
exact native paired units, rejects zero and fee-on-transfer deltas, increments
`unallocatedPairedRevenue`, and immediately checks that the physical paired
balance still covers the reserve (`contracts/Transmuter.sol:2871-2882`). Every
paired outflow and raw free-balance view uses `_freePairedBalance`, which
subtracts the reserve and reverts if it is underbacked
(`contracts/Transmuter.sol:1717-1722,1883-1920,4028-4040`). Allocation to
junior or senior lenders is deliberately absent. The entrypoint deliberately
does not acquire Transmuter's reentrancy guard: paid phi reaches it through
`redeemTrancheShares -> RedemptionEngine -> CuratorRegistry -> RevenueDistributor`
while the outer redemption already holds that guard. The immutable
RevenueDistributor-only caller gate, exact transfer delta, reserve backing
check, and outer atomic rollback remain the safety boundary
(`test/CuratorPhiIntegration.t.sol`).

### 2.2 LtvDisco — externals (32 callable + 9 view + 12 admin)

#### Deposit lifecycle

- **`submitDeposit(asset, slot, amount, user, revenueDestination) → key`**
  (`LtvDisco.sol:L605`). The `manager` param is DELETED
  (docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23 — per-user
  manager machinery removed from the base organs). Preconditions:
  `amount ≥ config.minimumDeposit`, `¬assetAuction[asset].active`,
  and (Q83) `slot` enterable: `1 ≤ slot ≤ MAX_DISCO_SLOT (100; R134, was 90 until 2026-11-23)`, and inside
  the queue band with `assetQueue.active` if a queue exists (else
  `InvalidSlot` / `AssetQueueInactive`). `slot` is the deposit's LTV vote
  in whole percent. ERC-4626-style mint AT THE SLOT RATE:
  `vtMinted = amount × slot.vt / slot.mbrn` (1:1 into an empty pool) —
  LTV-C-02: fresh deposits land 1:1 effective MBRN. Writes
  `depositSlotOf[key]`, `_depositRevSnap[key] = slot.revPerVt` (C2: no
  claim on earlier revenue), checkpoints the LTV reading before and
  reseats it after. `AssetFullySlashed` is **[deprecated]** — a wiped
  slot restarts at a new epoch.
  Cap: `_userDepositKeys[user][asset].length < 100` (the former
  `_managedDepositKeys` cap is deleted with the manager machinery).
- **`depositOnBehalf(asset, slot, amount, recipient, affiliate) → depositId`**
  (`:L847`). The `manager` param is DELETED (§6 ruling above).
  Acquisition-only; delegates to `submitDeposit(..., address(0))`
  — the `revenueDestination` slot is hardcoded zero, never the passed
  `affiliate`. Q83: `slot == 0` (what `Acquisition.submitDeposit`
  forwards) is mapped to `_neutralSlot(asset)` — the slot at the asset's
  current stake-weighted LTV — so the deposit does not move the reading
  (owner decision D-4 in the memo). **Owner ruling 2026-08-20 ("no dormant flows"):** the
  `affiliate` param was previously silently dropped (LtvDisco.sol:859-886 fix).
  It now REGISTERS `affiliate` for `recipient` through the same list +
  guards `setAffiliate` uses (§2.2 affiliate) — cap
  `AFFILIATE_LIMIT`, dedupe against an already-known affiliate, skip on
  `affiliate == recipient` (self-referral) or `affiliate == 0`. Every
  guard is a silent SKIP, never a revert: a referral must never block
  the deposit itself. `AffiliateSet(recipient, affiliate, bytes32(0))`
  emitted only when a new row is actually pushed.
- **`requestUnstake(depositKey, vtAmount) → requestKey`** (`:L777`).
  Auth: `d.user == msg.sender`. **Auto-claims** revenue (LTVP-Mn-01) before
  recording the request. Blocked if asset has active emissions vote
  (LTVP-M-01) or active auction freeze.
  The key is `keccak256(abi.encode("unstake", depositKey, msg.sender,
  block.timestamp, ++_unstakeRequestNonce))` (R139). The counter makes every
  key its own, so two requests on one deposit in one block are two rows. A
  second request in the same block is accepted. No code rebuilds a key:
  consumers take it from the return value or from `UnstakeRequested`.
- **`completeUnstake(requestKey)`** (`:L851`). Permissionless within
  `[unlockTime, expireTime]`. LTVP-M-02 lockout: if last liquidation for
  asset was within `config.unstakingPeriod`, revert. LTVP-Mn-03:
  remaining post-burn effective balance must be ≥ `minimumDeposit` or
  full drain.
- **`cancelUnstake(requestKey)`** (`:L934`). Caller-self. No window gate (it
  is also the restake of an expired request). Ends in
  `_releaseUnstakeRequest` (R138): delete the row and, when the deposit still
  exists, release `depositPendingVt` and `pendingUnstakeVt`, rescale the
  owner's route votes and call `_capVoteSync`.
- **`acquisitionUnstake(depositKey, vtAmount)`** (`:L946`). Acquisition-only
  bypass of cooldown.
- **`moveDeposit(depositKey, newSlot, isLowerLTV)`**. Q83: a REAL move of
  the whole deposit to a HIGHER slot, immediate (`_moveDepositSlot`).
  Direction is derived from `depositSlotOf` — `isLowerLTV` or
  `newSlot < current` ⇒ `LowerLTVMoveDirectForbidden`; `newSlot ==
  current` ⇒ `InvalidSlot`. Reverts `AssetFrozenForAuction`,
  `DepositHasPendingUnstake`, `DepositWipedOut`. Auto-claims revenue.
  Drops a pending lower-LTV intent of the same deposit.
- **`requestLowerLTVMove(depositKey, asset, srcSlot, dstSlot, vtAmount) → id`**.
  Q83: `asset`/`srcSlot` must match the deposit (`IntentMismatch`),
  `dstSlot < srcSlot` and enterable, `vtAmount ∈ {0} ∪ [d.vaultTokens, ∞)`
  (`PartialMoveUnsupported`). One intent per deposit (a new one replaces
  the old). The stake stays in `srcSlot` — for the LTV AND the slash —
  until execution.
- **`executeLowerLTVMove(id)`**. Permissionless in `[unlockTime,
  expireTime]`. Q83: moves the stake (`_moveDepositSlot`); blocked while
  the asset's auction is active; a no-op clear if the deposit is gone.
- **`cancelLowerLTVMove(id)`**.
- **`updateDeposit(depositKey, newOwner, newRevenueDest, clearRevenueDest)`**
  (`:L1867`). The `newManager` / `clearManager` params are DELETED
  (docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23 — per-user
  manager machinery removed from the base organs). Auth is now
  **deposit-owner-only** for ownership change / revenue-dest change (the
  former "owner OR current manager for manager rotation" path is gone).

#### Manager fee change — DELETED

`requestManagerFeeChange`, `executeManagerFeeChange`,
`cancelManagerFeeChange`, `cleanManagerFee` are all **DELETED** along with
`_attachManager` / `_detachManager` and the `managedDepositKeysAt/Length`
views (docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23 — per-user
manager machinery removed from the base organs; all per-user management
consolidates into wrapper-vault families).

#### Affiliate

- **`setAffiliate(user, affiliate, label)`** (`:L1971`). **Pass-B-C-1 gate:**
  `affiliate != user` (else `AffiliateSelfRelabel`). Cap `AFFILIATE_LIMIT = 10`.
- **`removeAffiliate(affiliate)`** (`:L2006`). Caller-self.

#### Revenue + cross-organ

- **`addRevenue(bytes32 asset, uint256 amount)`** (`LtvDisco.sol:1261`). Auth:
  `revenueDistributor`. **Reverts `NoClaimantsForAsset(asset)` when
  `assetTotalVT[asset] == 0`** (LtvDisco.sol:1265) — a zero-VT credit would
  be permanently unclaimable (the C2 watermark bars retroactive claims), so
  it is rejected rather than parked. Otherwise pulls CDT, bumps
  `revenuePoolOf[asset]`. On the RevenueDistributor side this revert is
  caught (`_creditDisco` try/catch) and the disco portion is HELD in
  `heldDiscoFor` for a later `flushHeld` once claimants exist.
- **`addExcessYield(bytes32 asset, uint256 amount)`** (`LtvDisco.sol:1430`). Auth:
  `revenueDistributor`. Same **`NoClaimantsForAsset` guard when
  `assetTotalVT[asset] == 0`** (LtvDisco.sol:1437). Pulls CDT (LTV-M-01 /
  LTVP-M-08 fix — legacy was accumulator-only and silently drained from
  `addRevenue`'s deposits). Bumps `excessYieldOf` + `revenuePoolOf`.
- **`addDepositTokenRevenue(bytes32 asset, uint256 amount)`** (`:L1294`).
  Auth: `auctionContract`. Pulls MBRN, bumps `assetTotalMbrn` (rate
  goes UP).
- **`claimRevenueForUser(user, asset) → paid`** (`:L1134`). Pro-rata over
  per-asset `revenuePoolOf` against `userVT / assetTotalVT`; the former
  manager-fee deduction is DELETED (docs/CURATOR-INCENTIVE-ALIGNMENT.md §6,
  RULED 2026-08-23 — per-user manager machinery removed). Remaining legs:
  affiliate-fee split (equal across affiliates — port simplification of Rust
  time-decay) then residual-to-depositor. Every leg (affiliate,
  residual-to-depositor) pays `(1 − r)` of its own fee-sacrifice election
  and folds the forgone `r` share back into `revenuePoolOf[asset]` — see
  §4.2bis (STEP 3.5).

#### Bad-debt waterfall

- **`addBadDebt(bytes32 asset, uint256 amount) → reservedCdt`** (`:L1315`).
  Auth: CDP. Legacy entry; delegates to `_queueAuctionInternal`.
- **`queueAuction(bytes32 asset, uint256 residual) → reservedCdt`**
  (`:L1323`). Auth: CDP. Reservation entry (BD §2.1). R137: with nothing to
  reserve (no MBRN under the asset, or `residual == 0`) it returns 0 and
  writes nothing — no auction row, no freeze, no event (§4.3 STEP 2b).
- **`sendMBRNForSale(bytes32 asset, uint256 mbrnAmount, address buyer)`**
  (`:L1418`). Auth: Auction. Dual hard-cap, slash, drain, MBRN payout.
- **`clearBadDebtFreeze(bytes32 asset, uint256 cdtFulfilled)`** (`:L1519`).
  Auth: Auction. Idempotent lift; emits `AuctionFreezeLifted`.

#### Views (`:L1561-L1621`)

- `targetAverageLTV(asset) → uint256` (Q83) — the stake-weighted mean of
  the slot LTVs, `ltvWeightedMbrn × 1e16 / assetTotalMbrn`, clamped into
  the queue band and under `MAX_LTV_HARD_CAP`; 0 below the supply floor.
- `queryAverageLTV(asset) → uint256` — Disco's reading consumed by
  Collateral.currentMaxLTV. Q83: `targetAverageLTV` RATE-LIMITED to
  `MAX_LTV_MOVE_PER_PERIOD` (5 pp) per `LTV_GLIDE_PERIOD_S` (14 d) from the
  last checkpoint (`_ltvTrack`), 0 while unseeded (see §4.10).
  `raw < max(assetLtvSupplyFloor, MIN_DISCO_LTV_SUPPLY) ⇒ 0`
  (LTV-M-03, reopened→closed 2026-09-02: the per-asset floor defaulted to 0 and was
  never set by any deploy script, so the gate never fired; the 1,000-MBRN code
  constant in `lib/Constants.sol` is the renounce-proof hard floor the governance
  floor may only raise).
- `comparativeSupply(asset)`.
- Q83 views: `slotOf(asset, slot)`, `slotRevenueWeights(asset)`,
  `depositVotingBalanceOf(key)`, `pendingRevenueOf(user, asset)`,
  `ltvTrackOf(asset)`, and the public getters `slotBitmap`,
  `ltvWeightedMbrn`, `depositSlotOf`, `depositPendingVt`,
  `completedUnstakePayout`.
- `userBalanceOf(user, asset)`.
- `depositBalanceOf(depositKey)`.
- `isAssetFrozen(asset)`.
- `userDepositKeysAt/Length`. (`managedDepositKeysAt/Length` DELETED — §6 ruling.)
- `affiliateCountOf`, `affiliateAt`.

#### Admin (`:L543-L588`, `:L726-L746`, `:L1816`)

- `setCdpContract`, `setAuctionContract`, `setAcquisitionContract`,
  `setRevenueDistributor`, `setEmissionsVotingContract`,
  `setLiquidationEngineContract`, `setPointsSystemContract`,
  `setAssetLtvSupplyFloor` — owner.
- `createQueue(asset, minLTV, maxLTV)`, `removeQueue(asset)` — owner.
- `_applyConfigChange(field, newValue)` — timelocked, 9 fields.

#### GC

- `pruneExpiredUnstakes(keys[])` (`:L2044`) — permissionless. For each key:
  skip when the row is not active or `block.timestamp <= expireTime`; else
  `_releaseUnstakeRequest` (R138), the same release as the owner's
  `cancelUnstake`: the row is deleted, the reservation is given back, the
  stake votes again (routes and supply cap) and the deposit can move and
  change owner again. No MBRN moves and no vault token is burned. A request
  whose deposit was already removed is deleted with no other effect.
- `pruneExpiredLTVIntents(intentIds[])` (`:L2058`) — permissionless.

#### Stream 1 / Phase O — V3-route voting (Disco-stake-weighted top-5)

Mirrors `quint/solidity_lift/onboarding_oracle_voting.qnt`. Spec ref:
`specs/AUTONOMOUS_COLLATERAL.md §7`.

- **`proposeRoute(bytes32 asset, V3PoolSelector.Route route) nonReentrant`**
  Permissionless. Validates `route.length ∈ {1, 2}` (2-hop
  max). Appends to `routes[asset]` and to the LIVE set. No automatic
  vote — the proposer must vote separately.
  [R60, Q93 2026-11-18, PORT-ONLY bound — owner 2026-11-15: "make it O(1)
  or cap it"] At most `MAX_LIVE_ROUTES = 16` routes of an asset are live.
  `_routes[asset]` is append-only (an index is an id and is never reused).
  `_liveRoutes[asset]` holds the live ids, and `_voterTotalWeight`,
  `_syncVotesToStake`, `_clearVoterVotes` and `_recomputeActiveSet` run
  over it only. Before this they ran over every route ever proposed, and
  7,100 free proposals put `requestUnstake` over the per-transaction gas
  cap. `proposeRoute` reverts `RouteSetFull` when 16 are live.
- **`proposeRouteAndVote(bytes32 asset, Route route, uint256 weight) nonReentrant`**
  [R60] Proposes and votes `weight` of the caller's stake on the route in
  one call. In a full set the route replaces the WEAKEST live route (fewest
  votes; among equals the newest) and must bring strictly more votes
  (`RouteVotesNotAboveWeakest`). An evicted route cannot be voted
  (`RouteNotLive`), and its voters' weight is free at once.
- **`voteRoute(bytes32 asset, uint256 routeIdx, uint256 weight) nonReentrant`**
  (`:L2226`). Caller's Disco stake **in the asset's slot only** must
  cover `(votes[asset][routeIdx][msg.sender] + weight) ≤ stake`. Reverts
  `InsufficientDiscoStakeForVote` otherwise. Updates
  `votes / totalVotesByRoute / activeRouteIndices` and pushes the new
  top-5 to `Oracle.setRouteOracle` via `try/catch` (see §10 — pending
  hardening to emit `OracleRouteSyncFailed` event).
- **`unvoteRoute(bytes32 asset, uint256 routeIdx, uint256 weight) nonReentrant`**
  (`:L2246`). Inverse of `voteRoute`. Triggers `_recomputeActiveSet`.
- **`_recomputeActiveSet(bytes32 asset) internal`**
  Partial-sort the top-5 LIVE routes by `totalVotesByRoute` (then lowest
  id) and write to `activeRouteIndices[asset]`. Idempotent. [R60/R43] The
  stored indices are `uint32` (were `uint8`, which named a different route
  above id 255).
- **`projectedStartingLtv(bytes32 asset) public view → uint256`**
  (`LtvDisco.sol:2569`). **Phase O.1.A — landed.** Peer-ranked
  algorithm; replaces the prior `MAX_STARTING_LTV`-pinned placeholder.
  Steps:
  1. Score the candidate: `myScore = _scoreAsset(asset)`.
  2. Enumerate peers via
     `Collateral.peersForOnboarding(asset) → bytes32[]` (onboarded
     AND out-of-window; `asset` excluded). Try/catch wrapped — Collateral
     unwired ⇒ empty peer set.
  3. **Edge:** `|peers| == 0 ⇒ MAX_STARTING_LTV / 2` (conservative
     midpoint when ranking has no signal).
  4. **Edge:** `myScore == 0 ⇒ 0` (unscoreable asset cannot bootstrap
     with non-zero risk capacity).
  5. Otherwise: `rank = |{p : score(p) < myScore}|`,
     `percentile = rank × 1e18 / |peers|`,
     `result = min(percentile × MAX_STARTING_LTV / 1e18, MAX_STARTING_LTV)`.
- **`_scoreAsset(bytes32 asset) internal view → uint256`**
  (`LtvDisco.sol:2467`). Phase O.1.A. Returns
  `bestTvl × volInverse / 1e18` where `bestTvl` is the maximum averaged
  liquidity across the asset's V3 candidate routes (try/catch wrapped at
  the route-probe and vol-probe boundaries so a broken pool cannot DoS
  the view), and `volInverse = max(0, 1e18 − routeVolProxy)`. Returns
  0 when `v3Factory == 0`, the route enumeration returns empty, every
  pool fails its probe, or the volatility proxy saturates at 1e18.
- **`bootstrapAssetIfNeeded(bytes32 asset) external`** (`LtvDisco.sol:3145`).
  Permissionless entry. No-op if `asset` is already registered;
  otherwise calls `_bootstrapAsset`.
- **`_bootstrapAsset(bytes32 asset) internal`** (`LtvDisco.sol:3158`).
  Runs seven labelled steps (source comments STEP BA-1 … BA-7):
  - **BA-1..BA-5** — cache `decimals()` via `DecimalNormalizer`;
    fee-on-transfer probe (reverts `FeeOnTransferTokenRejected` /
    `FeeOnTransferAsset` if a 0-amount transfer moves a balance); enumerate
    V3 routes (`V3PoolSelector.enumerateCandidateRoutes`); pick the
    highest-averaged-TVL initial active route; cap
    `startingLtv = projectedStartingLtv(asset)`; register on Collateral via
    `maybeOnboard(asset, route, startingLtv, windowEnd)`.
  - **BA-6 — R4 atomic oracle push** (`:3247-3275`). Seeds the allowed-quote
    set with the route's terminal quote, then: in a **production** bootstrap —
    `oracleContract != 0 ∧ v3Factory != 0` — a selectable route MUST exist and
    the `Oracle.setRouteOracle` push MUST succeed, else the whole onboard
    reverts `BootstrapOracleRouteFailed(asset)` (`:2494`). This REPLACES the old
    swallow-all `try/catch` that left an asset `assetBootstrapped = true` with no
    price route and no retry path (the half-onboard bug). When `v3Factory == 0`
    routes arrive out-of-band via route voting (`_syncRouteToOracle`, the
    graceful `oracleSyncDiverged` path) so a route-less bootstrap is the normal
    two-phase onboard — permissive; `oracleContract == 0` (harness) likewise
    permissive.
  - **BA-7 — three-organ self-wire** (`:3277-3298`, PORT-ONLY AAW-R3). Iff the
    denom is the token-address trust anchor
    (`bytes32(uint256(uint160(token))) == asset`), performs three create-once
    cross-organ registrations in the SAME tx, each gated on its wired address
    and with NO `try/catch` (any organ revert aborts the whole bootstrap):
    `Cdp.setAssetToken(asset, token)` (if `cdpContract != 0`);
    `LiqQueue.addQueue(asset, LQ_DEFAULT_MAX_PREMIUM, LQ_DEFAULT_BID_THRESHOLD,
    token)` (if `liqQueueContract != 0`);
    `LiquidationEngine.setCollateralToken(asset, token)` (if
    `liquidationEngineContract != 0`). Legacy `bytes32`-label denoms (genesis
    WETH, …) do NOT round-trip and skip BA-7 — they stay owner-launch-wired. See
    `specs/AUTONOMOUS_COLLATERAL.md` §12.

Stream 1 setters:

- `setStream1V3Factory(address factory) onlyOwner` — Uniswap V3 factory.
- `setStream1QuoteTokens(address[] tokens) onlyOwner` — USDC/USDT/WETH.
- `setStream1Oracle(address oracle) onlyOwner` — Oracle for setRouteOracle pushes.
- `setLiqQueueContract(address liqQueue_) onlyOwner` — PORT-ONLY (AAW-R3;
  `LtvDisco.sol:684`). Wires the LiqQueue the disco self-wires at STEP BA-7.
  Launch-window only (dies at renounce); event `LiqQueueContractUpdated`. The
  LiqQueue must grant this disco reciprocally via `LiqQueue.setLtvDiscoContract`.
- `setCapVoteHook(address hook) onlyOwner` — PORT-ONLY (R136). SET-ONCE:
  reverts `CapVoteHookNotAContract` when `hook` has no code and
  `CapVoteHookAlreadySet` on a second call. Event `CapVoteHookSet`.
- **The cap-vote hook, `_capVoteSync(asset, key, owner)` (private, R136).**
  Called AFTER the state writes of: `requestUnstake` (STEP 6),
  `completeUnstake` (last line; a removed deposit reads as owner zero),
  `_releaseUnstakeRequest` (when the deposit exists; reached from
  `_cancelUnstake` and, since R138, from `pruneExpiredUnstakes`),
  `acquisitionUnstake` (last line),
  `_moveDepositSlot` (STEP MV-4) and the owner change in `updateDeposit`.
  Behaviour: no code at `capVoteHook` ⇒ return. Else
  `try hook.onDepositChange(asset, key, owner)` with NO gas limit. On a revert:
  if `gasleft() < CAP_VOTE_HOOK_MIN_GAS / 63` (300,000 / 63) the whole call
  reverts `CapVoteHookStarved` (EIP-150: the caller chose the gas and could
  otherwise starve the hook and keep its stake counted); otherwise emit
  `CapVoteHookFailed(asset, key)` and go on. So a reverting hook never blocks
  an unstake, a move or a transfer (owner rule 2026-11-17).
  `DiscoCapVoting.sync(asset, [key])` repairs the vote's record afterwards.

### 2.3 RevenueDistributor — externals

#### 2.3.1 `recordRevenue(bytes32 asset, uint256 amount)` (`:L340`)

- **Auth:** `msg.sender == cdpContract ∨ revenueSources[msg.sender]` else
  `NotAuthorized` (R-1 / RDP-1 fix; previously permissionless drain).
- **Preconditions:** `amount > 0`; CDT must already sit at this contract.
- **State writes:**
  ```
  perAssetRevenueAttribution[asset] += amount
  epochRevenueAccumulation[asset]   += amount
  ```
- **Events:** `RevenueDeposited(asset, amount, msg.sender)`.

#### 2.3.1a `recordPairedRevenue(uint256 amount)`

- **Auth:** `transmuterOnlyRevenueSources[msg.sender]` must be true. This is a
  separate allowlist from CDT `revenueSources`.
- **Units and flow:** pull exactly `amount` native paired-token units, approve
  the wired Transmuter, call `acceptPairedRevenue(amount)`, clear any residual
  allowance, and require the RevenueDistributor's paired balance to return to
  its pre-call value.
- **Separation:** this path does not touch CDT epoch attribution, founder skim,
  Disco, junior/senior tranche distribution, protocol reserve, swap volume, or
  usage fees (`contracts/RevenueDistributor.sol:511-535`).

This is only the paired-revenue reserve foundation. No production bridge source
is currently allowlisted or wired by deployment, and no production allocation
consumes the Transmuter's reserve. The factory-bound CuratorBondEscrow now holds
the independent bridge custody and enforces its AUM floor, but bridge advances,
receivables, automatic recovery, and this production revenue route remain
unimplemented.

#### 2.3.1b COLLECT-on-repay — no auto-pull (`_pullBasketRevenue` DELETED 2026-08-10)

The prior `_pullBasketRevenue()` internal — which ran at a STEP D-0 of
`distribute` and called the now-deleted `Debt.takeRevenue()` to MINT
`basket.pending_revenue` CDT into this contract under the synthetic key
`BASKET_REVENUE_ASSET = bytes32("CDT")` — is **GONE**, together with that
key and STEP D-0. Revenue is no longer pulled or minted at distribute time.

Under COLLECT-on-repay, interest revenue arrives as REAL CDT paid by
borrowers: `Cdp.repay` / `closePosition` split each payment and forward the
interest slice to this contract, calling `recordRevenue(denom, amount)`
once per attributed collateral denom (Cdp `_attributeRevenueByCollateral`,
oracle-value-weighted; zero-collateral positions fall back to
`p.borrowAsset`). `epochRevenueAccumulation[denom]` is therefore populated
by the CDP repay path and keyed by a **real collateral denom** — never the
synthetic `bytes32("CDT")`. The Debt basket's `pending_revenue` is now a
bookkeeping ledger only, drawn down by `Debt.settleRevenue`; the
RevenueDistributor no longer calls Debt at all. See 01-credit-core.md
§2.A.4 (repay STEP 3.5) and §2.B.3 (`settleRevenue`).

#### 2.3.2 `distribute(bytes32 asset) → uint256 distributedTotal` (`:L395`)

- **Auth:** anyone.
- **Preconditions:** `epochRevenueAccumulation[asset] > 0`. Window throttle:
  `block.timestamp ≥ lastDistributionTime + MembraneConstants.REVENUE_DISPERSAL_WINDOW_S`
  (R-8 / RDP-9). The window is the protocol constant (1 day) per
  Phase O Stream 3.D — the prior governance-set storage slot is gone.
- **bad-debt gate:** when `badDebtActive == true`, emits
  `EpochAccumulated` and returns `0` (no state mutation; spec qnt:171-172).
- **State writes (CEI ordering R-2 / RDP-10):**
  ```
  amount := epochRevenueAccumulation[asset]

  // STEP D-2.5 (PORT-ONLY): founder off-the-top skim — 1% of GROSS,
  // strict `<` expiry; feeSplit floors the cut, exact complement.
  gross := amount
  // The founder's switch is read HERE, at distribution, not at accrual.
  if founderRevenueRecipient != 0 ∧ block.timestamp < founderRevenueExpiry ∧ ¬founderSkimOff:
      (founderPortion, amount) := feeSplit(FOUNDER_REVENUE_RATIO, amount)

  reservePortion := amount × s.reserve_ratio / 1e18
  discoPortion   := amount × s.disco_ratio   / 1e18
  juniorPortion  := amount × s.junior_ratio  / 1e18
  seniorPortion  := amount − reservePortion − discoPortion − juniorPortion
                                        // senior absorbs rounding remainder

  reserveAccumulation               += reservePortion          // STEP D-4
  epochRevenueAccumulation[asset]   := 0                       // STEP D-5 (CEI)
  lastDistributionTime              := block.timestamp

  // STEP D-5.5 (PORT-ONLY): founder skim push — first external call,
  // after the CEI drain. PUSH (safeTransfer), not approve-pull: the
  // FounderRevenue vault is passive.
  if founderPortion > 0:
      cdt.safeTransfer(founderRevenueRecipient, founderPortion)
      emit FounderRevenueSkimmed(asset, founderPortion)

  // STEP D-6: senior haircut refill priority
  if seniorPortion > 0 ∧ transmuter != 0:
      cdt.forceApprove(transmuter, seniorPortion)
      seniorConsumed := transmuter.refillSeniorClaim(asset, seniorPortion)
      cdt.forceApprove(transmuter, 0)
      seniorConsumed := min(seniorConsumed, seniorPortion)     // defensive clamp
      seniorHaircutHeld           += seniorConsumed            // analytics-only
      seniorHaircutHeldFor[asset] += seniorConsumed

  // STEP D-7: senior remainder credit — HELD on unset or credit-revert
  seniorOut := seniorPortion − seniorConsumed
  if seniorOut > 0:
      if transmuter != 0 ∧ _creditTrancheRevenue(asset, seniorOut, false):  // forceApprove + ITransmuterAddRevenue.addRevenue(asset, junior=false)
          emit SeniorCredited
      else:                                                    // sink unset OR credit reverted
          heldTransmuterSeniorFor[asset] += seniorOut          // CDT stays in contract
          _noteHeldAsset(asset); emit TodoSeniorCreditUnset
  // STEP D-8: junior credit — HELD on unset or credit-revert
  if juniorPortion > 0:
      if transmuter != 0 ∧ _creditTrancheRevenue(asset, juniorPortion, true):
          emit JuniorCredited
      else:
          heldTransmuterJuniorFor[asset] += juniorPortion
          _noteHeldAsset(asset); emit TodoJuniorCreditUnset

  // STEP D-9: disco credit — APPROVE+PULL (not transfer), HELD on unset/revert
  if discoPortion > 0:
      if discoExcessYield != 0 ∧ _creditDisco(asset, discoPortion):  // forceApprove + addExcessYield (Disco PULLS)
          emit DiscoCredited
      else:
          heldDiscoFor[asset] += discoPortion
          _noteHeldAsset(asset); emit TodoDiscoUnset
  // RevDist lender-pool cleanup: lenders are not a separate destination;
  // the disco-portion always routes to the wired Disco (or is held).
  ```
- **Events:** `Distributed` (`totalAmount` = GROSS, pre-skim), optional
  `ReserveAccumulated`, `FounderRevenueSkimmed`,
  `JuniorCredited`, `SeniorCredited`, `DiscoCredited`, and (when a sink is
  unset or its credit reverts) `TodoTransmuterUnset`, `TodoDiscoUnset`,
  `TodoJuniorCreditUnset`, `TodoSeniorCreditUnset`, `DiscoCreditFailed`,
  `TrancheCreditFailed`, `SeniorRefillFailed`.
- **Return (SEV-4 fix, RevenueDistributor.sol:829-839):** `distributedTotal =
  recapConsumed + deliveredJunior + deliveredSenior + deliveredDisco +
  seniorConsumed + founderPortion` — the sum of the amounts each leg
  **actually DELIVERED**, not the intended portions. `deliveredJunior/Senior/
  Disco` are set ONLY on the successful-credit branch (STEP D-7/D-8/D-9); a
  portion whose sink was unwired or whose credit reverted is parked in
  `heldTransmuter{Junior,Senior}For` / `heldDiscoFor` and is EXCLUDED from
  the return. `recapConsumed` / `seniorConsumed` (pulled by the Transmuter)
  and `founderPortion` (pushed unconditionally) are delivered by
  construction. Reserve stays in-contract and is likewise excluded. Before
  this fix the return summed the intended `junior/senior/disco` portions even
  when the CDT was merely held — overstating distribution to any caller that
  trusted the value.

The `forceApprove(transmuter, seniorPortion)` BEFORE
`refillSeniorClaim` (Track 2.D fix) is load-bearing because the
Transmuter pulls via `safeTransferFrom`; without the approval the
refill silently drops to zero. Approval is cleared after the call.

**`_creditDisco` = approve-then-pull (BUGFIX).** The real
`LtvDisco.addExcessYield` (`LtvDisco.sol:1326`) PULLS its input via
`safeTransferFrom(msg.sender, this, amount)`, exactly like the Transmuter
credit hooks. The pre-port D-9 did `safeTransfer(disco, x)` AND then called
`addExcessYield`, so against the real Disco the value moved twice — and with
no approval set, the pull reverted in production. It was masked in tests by a
mock that recorded the amount but never pulled (the mock-tautology blindspot;
formal-verification **L0**). `_creditDisco` now `forceApprove`s and lets Disco
pull, mirroring `_creditTrancheRevenue`, and clears the allowance after.

**Held-revenue routing (port-only).** When a sink (`transmuter` /
`discoExcessYield`) is `address(0)` at distribute time — or wired but its
credit call reverts — the corresponding CDT portion is recorded in
`heldTransmuter{Junior,Senior}For` / `heldDiscoFor` and the CDT stays in this
contract (never stranded as opaque balance). `flushHeld(asset)` and the
on-wire flush in `setTransmuter` / `setDiscoExcessYield` push it once the sink
is available. See §1.3 *Port divergence (sub-sink wiring + held revenue)*.

#### 2.3.3 `absorbFromReserve(uint256 amount) → uint256 absorbed` (`:L602`)

- **Auth:** `onlyCdp`.
- **State writes:**
  ```
  absorbed := min(amount, reserveAccumulation, cdt.balanceOf(this))    // R-5 clamp
  reserveAccumulation -= absorbed
  IMintableBurnableERC20(cdt).burn(this, absorbed)
  ```
- **Events:** `ReserveAbsorbed`.

#### 2.3.4 `toggleBadDebtFulfillment(bool active)` (`:L639`)

CDP-only gate. **No `nonReentrant`** (intra-protocol callback; would
deadlock the cascade per inline `REENTRANCY:` comment).

#### 2.3.5 `flushHeld(bytes32 asset) → uint256 flushed` (`:L971`)

- **Auth:** anyone (permissionless crank — only moves protocol CDT to the
  canonical protocol sinks; no attack surface).
- **Effect:** pushes any `heldTransmuter{Senior,Junior}For[asset]` (senior:
  haircut-refill FIFO priority, then remainder) and `heldDiscoFor[asset]` to
  the now-wired sinks. Resilient: a reverting sink leaves the unflushable
  portion held (re-credited to the ledger) for a later retry.
- **Events:** `HeldRevenueFlushed`, plus the per-credit events.

#### 2.3.6 `heldAssets() → bytes32[]` (`:L980`, view)

Enumerable set of assets that have ever accrued held revenue (deduped,
append-only) — the iteration domain for the on-wire flush.

#### 2.3.7 Admin (post Phase O Stream 3.A + 3.D, + docket #4 sub-sink wiring)

- The one-shot `initialize(cdpContract, discoExcessYield, transmuter)`
  (Stream 3.A) wires all three at deploy when ready. `cdpContract` is
  required; the two sinks may be deferred (`address(0)`).
- **`setTransmuter(address)` / `setDiscoExcessYield(address)` — SET-ONCE
  (docket #4).** Re-added for the deferred-wiring case (the deploy initializes
  the sinks to `address(0)`; see `DeployLiquidationCore.s.sol:194`). Owner-only,
  `nonReentrant`. Each wires its sink **only from `address(0)`** — re-pointing a
  wired sink reverts `SinkAlreadyWired` (immutability-after-wire preserves the
  Stream-3.A intent that a compromised owner cannot redirect held revenue).
  On wire they auto-flush all held revenue for that sink (bounded by the
  held-asset count; resilient).
- `setRevenueSource` — owner.
- `setLendersFor` — DELETED (Phase O Stream 3.D). The per-asset
  lender count is now derived autonomously from the wired
  `lendingPool` via `lenderCount(asset)`.
- `setRevenueDispersalWindow` — DELETED (Phase O Stream 3.D). The
  window is the protocol constant
  `MembraneConstants.REVENUE_DISPERSAL_WINDOW_S = 1 day`.
- `_applyConfigChange("revdist.split", ...)` — timelocked.

### 2.4 Auction — externals (12 callable + 8 admin + 6 view)

#### 2.4.1 `startAuction(bytes32 denom, uint256 amount)` (`:L337`)

- **Auth:** `owner ∨ positionsContract ∨ stakingContract`.
- **Preconditions:** `denom != config.cdtDenom`
  (`inv_no_cdt_in_fee_auctions`). `amount > 0`.
- **State writes:**
  ```
  if feeAssetToken[denom] != 0:
      feeToken.safeTransferFrom(msg.sender, this, amount)          // AUC-M-03 pull
  if feeAuctions[denom].exists:
      feeAuctions[denom].auctionAssetAmount += amount               // top-up; preserves start time
  else:
      feeAuctions[denom] := { denom, amount, now, exists=true }
  ```

#### 2.4.2 `swapForFee(bytes32 denom, uint256 paid) → uint256 payout` (`:L400`)

- **Auth:** anyone.
- **Preconditions:** `feeAuctions[denom].exists ∧ feeAssetToken[denom] != 0 ∧ paid > 0`.
- **Discount:** `d := _getDiscountRatio(a.auctionStartTime)` ∈ `[initialDiscount, DISCOUNT_CAP=99e16]`.
  `delayWindowM` defers discount onset.
- **Math:**
  ```
  effFactor   := 1e18 − d
  grossPayout := paid × effFactor / 1e18
  payout      := min(grossPayout, a.auctionAssetAmount)
  remaining   := a.auctionAssetAmount − payout
  if remaining ≤ 1: delete feeAuctions[denom]      // dust drain qnt:248
  else: feeAuctions[denom].auctionAssetAmount := remaining
  ```
- **External calls:**
  ```
  Tokenfactory.pull(cdt, msg.sender, this, paid)
  feeToken.safeTransfer(msg.sender, payout)
  if revenueRouter != 0:                                    // AUC-D-01
      cdt.safeTransfer(revenueRouter, paid)
      revenueRouter.recordRevenue(denom, paid)
  ```
- **Events:** `FeeSwap`, `ProceedsForwardedToRevDist` or `ProceedsHeldForSweep`.

#### 2.4.3 `removeAuction()` (`:L494`)

Owner / positions only. `_clearMBRNSale()` — iterates `saleAssets`,
calls `ltvDiscoSink.clearBadDebtFreeze(asset, cdtFulfilled)` per
active allocation (AUC-M-01 / A-D-04) in try/catch (admin priority
over misbehaving sink), then deletes everything.

#### 2.4.4 `startMBRNSale(uint256 maxCdt, bytes32 asset, uint256 mbrnAllocation)` (`:L517`)

- **Reentrancy (R125, 2026-11-23):** NOT `nonReentrant`. It is an
  intra-protocol callback behind the LtvDisco caller gate.
  `concludeUnsoldBlacklistAuction` holds this contract's guard while
  `Cdp.routeFrozenToBadDebt` runs the waterfall, and the waterfall's Disco step
  opens the MBRN sale here. With the guard every frozen write-off reverted
  `ReentrancyGuardReentrantCall` when the asset had any Disco stake.

- **Auth:** `msg.sender == ltvDiscoContract`. `maxCdt > 0 ∧ mbrnAllocation > 0`.
- **State writes:**
  ```
  if ¬mbrnSaleActive:
      mbrnSale := { maxCdt, 0, now, msg.sender }; mbrnSaleActive := true
  else:
      mbrnSale.maxCdt += maxCdt                                       // A-D-08 accumulate

  if saleAssetActive[asset]:                                          // A-D-08
      saleAlloc[asset].mbrnAllocated += mbrnAllocation
      saleAlloc[asset].cdtBadDebt    += maxCdt
  else:
      saleAlloc[asset] := { asset, mbrnAllocation, 0, maxCdt, 0 }
      saleAssetActive[asset] := true
      saleAssets.push(asset)
  ```

#### 2.4.5 `fulfillBadDebt(bytes32 asset, uint256 sentCdt) → (applied, refund)` (`:L580`)

- **Auth:** anyone (`mbrnSaleActive ∧ saleAssetActive[asset] ∧ sentCdt > 0`).
- **Math:**
  ```
  outstanding := alloc.cdtBadDebt − alloc.cdtFulfilled
  applied     := min(sentCdt, outstanding)
  refund      := sentCdt − applied
  ```
- **External calls:**
  ```
  Tokenfactory.pull(cdt, msg.sender, this, applied)
  alloc.cdtFulfilled       += applied
  mbrnSale.cdtFulfilled    += applied
  if debtBurnSite != 0:                                              // A-D-09
      cdt.forceApprove(debtBurnSite, applied)
      debtBurnSite.burnAgainstBadDebt(applied)
      cdt.forceApprove(debtBurnSite, 0)
  if assetDone:
      _terminateAsset(...)
      ltvDiscoSink.clearBadDebtFreeze(asset, cdtFulfilledLocal)
  ```
- **Events:** `BadDebtFulfilled`, optional `BadDebtBurned`.

#### 2.4.6 `buySuppliedMBRN(uint256 depth, address buyerOverride, uint256 sentCdt) → (mbrnPaid, cdtUsed)` (`:L669`)

- **Auth:** anyone; `recursiveCall` requires `msg.sender == address(this)`
  (back-compat — internal-loop replaces self-call per AUC-Mn-02).
- **Loop:** internal `_buy` over `_firstActiveAsset()` bounded by
  `MAX_BUY_RECURSION_DEPTH = 3`. Each step:
  ```
  d            := _getDiscountRatio(mbrnSale.auctionStartTime)
  priceFactor  := 1e18 − d ∈ [1e16, 1e18)
  outstandingMbrn := alloc.mbrnAllocated − alloc.mbrnUsed
  outstandingCdt  := alloc.cdtBadDebt    − alloc.cdtFulfilled
  mbrnLimitedCdt  := outstandingMbrn × priceFactor / 1e18
  cdtUsed       := min(sentCdt, outstandingCdt, mbrnLimitedCdt)
  mbrnPaid      := (cdtUsed == mbrnLimitedCdt) ? outstandingMbrn
                                               : cdtUsed × 1e18 / priceFactor
  require mbrnUsed + mbrnPaid ≤ mbrnAllocated                 // STEP E — hard cap
  alloc.mbrnUsed       += mbrnPaid
  alloc.cdtFulfilled   += cdtUsed
  mbrnSale.cdtFulfilled += cdtUsed
  ltvDiscoSink.sendMBRNForSale(asset, mbrnPaid, buyer)        // external, post state-update
  if mbrnUsed ≥ mbrnAllocated ∨ cdtFulfilled ≥ cdtBadDebt:
      _terminateAsset(...)
      ltvDiscoSink.clearBadDebtFreeze(asset, cdtFulfilledLocal)
  ```
- **Top-level only:** pull all `sentCdt` from buyer up front; refund
  `carry` at the end.

#### 2.4.7 Admin (`:L835-L903`)

```
setCdpShortfallHandler   — owner.
setLtvDiscoSink          — owner.
setLtvDiscoContract      — owner.
setFeeAssetToken         — owner.
setRevenueRouter         — owner. (open follow-up §10: no timelock)
setDebtBurnSite          — owner. (open follow-up §10: no timelock)
sweepCdtTo               — owner; reverts with RouterAlreadyWired when revenueRouter != 0.
_applyConfigChange       — timelocked; 8 fields with range gates.
```

---

## 3. Tranche accounting (Transmuter)

### 3.1 TrancheState

```
TrancheState { uint256 vault_token_supply; uint256 total_staked; }
```

Per-share **rate**:

```
r(asset, j) := total_staked[asset][j] × DECIMAL_FRACTIONAL / vault_token_supply[asset][j]
```

Invariant (per asset, junior):

```
inv_rate_monotonic:    r_t+1 ≥ r_t          (across non-slash mutations)
```

Slash paths intentionally violate `inv_rate_monotonic` on `total_staked`
only; the snapshot is taken **after** the mutation so the assertion
goes through vacuously (T-9). Foundry handler observes the witness.

### 3.2 enterVault — share mint

For first depositor in `(asset, j)` (no share exists):
```
ts.vault_token_supply == 0   ⇒   _poolOrphanStake(asset, j, ts, 0);  // R40 review F1: ownerless
                                 newShares = amount                   // residue to undistributedFees
```

Otherwise (proportional mint at rho = (T + D)/S, rounds down):
```
newShares = amount × ts.vault_token_supply / (ts.total_staked + D)
```

**R40 (2026-10-13) — no mint without a price.** The legacy first branch also
fired on `ts.total_staked == 0` with shares outstanding (a WIPED tranche) and
minted 1:1, so the worthless shares took part of the new stake ("zombie
shares": a full senior wipe let old holders claim half of the next deposit;
planted shares took 998 of 1,000). Now `S > 0 ∧ (T + D)·1e9 < S` reverts
`TrancheWiped` — T + D == 0 and dust prices below 1e-9 per share alike (a
dust price explodes `amount × S / den` until exits overflow on `vt × T`).
The tranche reopens when EVERY holder exits (S → 0, exits pay 0), or when
revenue lifts the price — only where revenue can reach it: not an explicit
senior tranche the global senior is exposed to (the s:E split sends it all to
G while s == 0), not the global senior itself (E == 0 while G == 0), and the
vaults never exit zero-value shares on their own (R40 review F2; a reset path
is an open owner decision). A non-zero amount that would mint 0 shares reverts
`ZeroSharesMinted` (it would otherwise vanish into T — the inflation shape).
Populated-tranche math (T > 0 above the floor, S > 0) is unchanged.

### 3.3 exitVault — share burn (rounds down)

```
stake = vtAmount × ts.total_staked / ts.vault_token_supply       // floor
```

Pays `stake` of **CDT** regardless of deposit shape (Quint:451-531).
This is why `B-2 / P-19` matters: the CDT balance backing the
`stake` payout obligation must not be siphoned by paired→CDT swaps.

### 3.3bis Appreciation points — cost basis, POINTS ONLY (owner ruling 2026-08-20)

PORT-ONLY, no Rust analogue — "no dormant flows: affiliates paid &
pointed for borrowing, lending and risk management." The Rust reference
(`execute_enter_vault`, `membrane-core/contracts/transmuter/src/contract.rs:486-491`)
only ever REGISTERED a transmuter affiliate and never paid one a cent;
the Solidity port carried that gap forward honestly (§2.1.7's SEV-3
note). This mechanism is the resolution the owner chose: not
funds-out-of-principal (rejected — see the `enterVault` OPEN SPEC ITEM
comment at `Transmuter.sol:1471-1474`, which explains why a real
fee-on-deposit would break tranche conservation or let a depositor
rebate their own deposit), but **POINTS on realized share-price
appreciation at exit**. No CDT ever moves for this; the conservation
argument at `Transmuter.sol:1425-1490` (§0.4/§9.2 in this doc) is
untouched by construction.

**Cost basis** (`costBasis[user][asset][junior]`, `Transmuter.sol:283-290`)
tracks each user's CDT-equivalent principal per tranche, in the same
units as `TrancheState.total_staked`:
- **Credited** on `enterVault` (§2.1.7, full `trancheAmounts[i]`).
- **Moved** (not credited or realized) on `transferDepositOwnership`
  (§2.1.13), proportional to shares moved, floored. A tranche move
  (§2.1.14, R40) is exit + enter by value: the source leg prorates out and
  realizes like an exit; the target leg credits the moved value.
- **Prorated out and realized** on every share-BURNING exit path:
  `exitVault` (§2.1.8), `drawForLiquidation` (`Transmuter.sol:2328`, the
  involuntary liquidation-walk draw — §9's `ITransmuterDrawTracker`
  seam), and `repayUserDebt` (§2.1.12).
- **Independent of the sacrifice tithe** (§3.3ter): the tithe ledger
  (SacrificeLedger satellite) runs its own Y-accumulator debt
  accounting and never reads or writes `costBasis` — the two ledgers
  are layered, not merged. `costBasis` continues to serve the r = 0
  population's exit-realization awards; active sacrificers' exit
  awards are skipped (their points flow through the ledger flush) but
  their basis bookkeeping still runs so r-flips stay correct.

**`_realizeAppreciation(user, asset, junior, vtExited, vtBefore, stake)`**
(`Transmuter.sol:1990-2032`):

```
basisOut := vtBefore == 0 ? 0 : basis × vtExited / vtBefore     // floor, prorate
costBasis[user][asset][junior] -= basisOut                       // ALWAYS, even if points unwired
if points.code.length == 0: return
realized := stake > basisOut ? stake − basisOut : 0
if realized == 0: return
awardLenderRevenue(user, realized)                                // depositor, Lender class
for each row in affiliates[user] (registration order, ratio capped at 100%):
    affPts := realized × fee_i / DECIMAL_FRACTIONAL
    awardAffiliateFee(affiliate_i, affPts, Class.Lender)           // Lender class — the
                                                                    // fee comes out of a
                                                                    // depositor's appreciation
```

Both award calls are `try/catch`-wrapped individually, and `_awardRealized`
returns before either call when the configured PointsSystem has no code
(`Transmuter.sol:2118-2144`). A reverting or code-less points peer can therefore
never brick the exit that triggered it (same best-effort house pattern as every
other `IPointsAwardable` call site, §6.2 in `03-auxiliary-economic.md`). Basis is
decremented UNCONDITIONALLY before `_awardRealized` is reached
(`Transmuter.sol:2096-2106`), so optional award failure cannot preserve stale
cost basis.

**Why `Lender` class, not a new class**: same rule as LtvDisco's
affiliate payments (owner ruling 2026-08-19, "affiliates earn fees in
the same vein that managers do, by fee, but in the class that their
affiliate is earning said fee in") — the fee is skimmed from a
depositor's Lender-class appreciation, so the affiliate earns
Lender-class weight too. See `03-auxiliary-economic.md` §6.2's weight-
source table.

### 3.3ter Sacrifice tithe ledger — keeper-free, O(1) (owner rulings 2026-08-20 → 2026-08-23)

Full derivation, the five identities with proofs, worked examples to
the wei, the loss-corner ruling, and the rounding table live in
`docs/SACRIFICE-TITHE-LEDGER.md`; the reference model is
`specs/models/sacrifice_tithe_model.py` (3000 random interleavings +
1500 order permutations, all green). This section is the wiring map.

**History:** the 2026-08-20 continuous settlement-burn design
(per-user `_settleSacrifice` cranks) and its aggregate pending-burn
successor were BOTH retired on 2026-08-23 — the first scales O(active
sacrificers) in cranks, the second failed its own acceptance test
(adjusted-rate exits deflate the pledge: the T-9 exit assert fires,
and non-sacrificer payouts were order-dependent at ~1% for ≥3 users).
The replacement is a DEBT ledger, not a burn ledger.

**Mechanism** (state lives in the `SacrificeLedger` satellite —
`contracts/SacrificeLedger.sol`, Transmuter-only mutation auth,
SET-ONCE wiring both directions):

```
Y      : per-tranche cumulative yield-per-share, += R/S at every yield
         event (addRevenue, distributeSwapFees; NEVER on losses)
d_u    : per-sacrificer tithe debt, accrues r_u·vt_u·ΔY between touches
         (linear: r and vt are constant between touches); stored in
         raw² units so materialization is EXACTLY D-preserving
D      : Σ pending+stored tithes, O(1) via ΣrVt and Σ(rVt·Y_entry)
rho    : (T + D)/S — THE one quoted rate everywhere
claim  : vt·rho − d (zero-floored; the clamp provably never binds
         outside the MIN_PI regime)
π      : loss index (RULED Option B, pari passu): on loss L,
         π ·= (T−L)/T so every claim component scales uniformly;
         MIN_PI = 1e6 floor; full wipe ⇒ epoch bump (state folds to 0)
```

NO burns anywhere; exits DEBIT. Owner rationale for pari passu
(recorded 2026-08-23): "protecting base with E is false because yield
becomes the base as soon as it's earned."

**Identities** (asserted in `test_tithe_*` + `testFuzz_tithe_identities`):
1. exit at rho leaves rho invariant (T-9 harness redefined to rho);
2. mint at rho leaves rho invariant — `enterVault`'s mint denominator
   is `(T + D)`, or new depositors would scoop the pending boost;
3. yield events only raise rho;
4. Σ claims == T at all times (never-overstate; structural
   `min(claim, T)` payment cap at exits);
5. non-sacrificer payouts order-independent to ≤1 wei per prior exit.

**Hook map (Transmuter → ledger; every hook skipped while unwired —
bit-identical legacy behavior):**

| Hook | Sites |
|---|---|
| `onYield(a, j, R, S)` | `addRevenue`, `distributeSwapFees` (before the T bump) |
| `onLoss(a, j, L, T_before)` | `absorbFromJunior`, `absorbFromSenior`, `assignBadDebt` (both tranches) |
| `onTouch` + `onVtSet` | `enterVault` and the tranche move's target leg (`_creditTranche`: touch → mint at T+D → mirror sync) |
| `onExit(user, a, j, vt, T, S)` | `exitVault` — returns the rho-quoted payment net of the debt debit |
| `onDrawShares(user, a, j, cdt, T, S)` | `drawForLiquidation` (net-claim clamp), `repayUserDebt` (revert on shortfall) |
| `onTransfer(from, to, a, j, vt)` | `transferDepositOwnership` — debt moves pro-rata with shares |
| `currentD` / `claimOf` | mint denominator, T-9 harness, `previewSettledBalance`, `userStakeCdt` (LQ election bound quotes the NET claim — overstatement is queue insolvency) |

**Points**: the ledger accrues each sacrificer's FULL yield share
(`vt·ΔY`, un-tithed) against the same Y accumulator while their cached
r > 0, and returns it from each touch; the Transmuter awards it
best-effort via `awardLenderRevenue` (depositor-only per the standing
ruling; the (1+r) multiplier stays internal to PointsSystem). Dedup:
while cached r > 0 the exit-realization AWARD (§3.3bis) is skipped for
that (user, tranche); basis bookkeeping always runs.

**Election semantics**: r is CACHED per (user, tranche) and re-synced
from `PointsSystem.sacrificeRatioWad` at every touch. Tithe already
accrued at the old r is honored (it is priced into every quote others
have received); raising r only accrues forward. Retired surfaces:
`settleSacrifice` (no cranks exist to poke), `SacrificeSettled`, the
full-exit clamp (no burns ⇒ raw balances are authoritative again), and
`previewSettledBalance`'s burn fields (`pendingBurnVt` is now always 0;
`stakeValue` returns `claim = vt·rho − d`).

### 3.3quater Dormant paid lender-yield ownership index

`SacrificeLedger` also holds a separate policy-neutral paid-yield ownership
substrate keyed by `(asset, junior)`. The only mutation surface is
`recordPaidLenderYield(asset, junior, amountNative)` and
`consumePaidLenderYield(lender, asset, junior, amountNative)`, both
`onlyTransmuter`. No Transmuter call site reaches either hook yet, so allocation
and consumption remain intentionally dormant until a later activation. The
future upstream path must supply the asset, tranche side, and already-allocated
native amount. This ledger chooses no rate, junior/senior split, receipt source,
maturity, grace, payment route, or transfer policy, and it holds or transfers no
token (`contracts/SacrificeLedger.sol:381-435`).

The cumulative index is stored as `(wholeNative, fraction1e36)`. A lender's
entry anchor is advanced to the current split index whenever its mirrored VT
balance changes, so a new entrant inherits no prior allocation. `_setVt`
materializes the old balance first; therefore transfer, exit, and draw hooks
leave already-earned ownership with the pre-change holder. Paid-yield claims
and fractional remainders are outside the tithe epoch reset and survive full
wipe, zero balance, and later reentry
(`contracts/SacrificeLedger.sol:253-305,480-570`).

Each allocation independently computes `amount / supply` plus the fractional
remainder using `mulDiv` and `mulmod`. The split representation never evaluates
`amountNative * 1e36`, so it supports arbitrary token decimals and every native
amount representable by `uint256` without an amount-times-scale cap. Per-call
division residue remains in the explicit unallocated split, and an allocation
at zero supply remains wholly unallocated; neither can migrate to a later
holder. Consumption debits only materialized whole-native claims and preserves
fractional ownership. The conservation view proves:

```text
(indexedNative, indexedFraction)
  + (unallocatedNative, unallocatedFraction)
  = (totalInputNative, 0)
```

(`contracts/SacrificeLedger.sol:283-332,381-435,577-641`).

### 3.4 Senior-haircut snapshot ledger (BAD_DEBT_WATERFALL §5)

```
absorbFromSenior(asset, amount):
    s := trancheStates[asset][false]
    absorbed := min(amount, s.total_staked)
    s.total_staked     -= absorbed
    totalTrancheStaked -= absorbed
    residual := amount − absorbed
    if residual > 0:
        _openHaircutEpoch(asset, residual, s.vault_token_supply)
    return (absorbed, residual)

_openHaircutEpoch(asset, residual, vts):
    e := ++epochId[asset]
    snapshotShares[e][asset]      := vts
    outstandingClaim[e][asset]    := residual
    _initialResidualAt[e][asset]  := residual
    if oldestOpenEpoch[asset] == 0: oldestOpenEpoch[asset] := e
```

**Per-user join-epoch** captures the `epochId[a]+1` value the FIRST
time the user takes a senior position (via `enterVault` or
`requestTrancheUpdate`). T-10 resets it on full senior exit. P-6
preserves it on `transferDepositOwnership` (the receiver inherits
the sender's value — see §2.1.13).

**Pro-rata entitlement per epoch `e`:**

```
totalShares    = snapshotShares[e][asset]
userShare      = shareAtSnapshot[e][asset][user]
consumedSoFar  = _initialResidualAt[e][asset] − outstandingClaim[e][asset]
entitlement(user, e) = consumedSoFar × userShare / totalShares
delta(user, e) = max(0, entitlement(user, e) − _epochClaimPaid[user][asset][e])
```

`§5.3` exclusion: `seniorJoinedAtEpoch[asset][user] > e` ⇒ `delta = 0`.

### 3.5 transmute — paired↔CDT swap and the P-19 composition model

`transmute(cdtIn, amount, recipient) → (received, fee)`:

```
fee := allowlisted ? 0 : amount × usage_fee / 1e18
received := amount − fee     // 1:1 swap

if cdtIn:
    require pairedAsset.balanceOf(this) ≥ received
else:
    require cumulativePairedSwappedIn + received ≤ cumulativePairedDeposited   // LP floor
    cdtBal      := cdt.balanceOf(this)
    reserved    := seniorRefillEscrow            // ★ P-19: escrow ONLY
    cdtAvail    := max(0, cdtBal − reserved)
    require cdtAvail ≥ received
```

**Design intent (2026-07-02, supersedes the B-2 framing):** all
Transmuter assets are tranched, and **tranche deposits ARE the swap
inventory** — providing counterparty liquidity is what stakers earn
`usage_fee` + revenue for. Stake is a denomination-blind VALUE claim;
exits pay via the proportional/preferred-with-fallback split (§2.1.6),
never guaranteed in-kind. Only `seniorRefillEscrow` (CDT owed to a
haircut snapshot) is reserved from swaps — and from the
`WithdrawAs.CDT` exit preference, which uses the same escrow-only
bound.

**Composition steering** happens on the DEPOSIT side: the STEP 4c
alignment gate (`cdtTargetRatio` ± `compositionLeeway`, with the
`deployedPairedAsset` floor) only admits deposits that keep the on-hand
mix near target or move it there. Swaps skew the mix; deposits restore
it.

**Accepted residual (design property):** during a paired-asset depeg,
tranche LPs bear the depeg on swapped-in flow — bounded by the LP
floor, compensated by fees. Inherent peg-pool LP exposure.

**History:** the Track 1.D interim bound (`escrow + totalTrancheStaked`)
was the audit-driven conservative stopgap; it over-reserved (stake
includes paired-side value) and drove swap capacity to ~0. Removed with
the P-19 port. See B-2/B-11 DISPOSITION in
`audit/M1-Cdp-Transmuter-reaudit.md`.

### 3.6 `repayUserDebt` (P-3)

Burns shares = `ceildiv(cdtAmount × vts, total_staked)` (rounds shares
**up** so the user is debited at least `cdtAmount` of stake — pro-rate
direction). `total_staked -= cdtAmount` (exactly), `vault_token_supply
-= sharesToBurn`. Approves CDP for `cdtAmount`, calls
`ICdpRepay.repay`. Forwards CDP refund (over-payment branch) to user
via balance-diff `(cdtPre − cdtPost) < cdtAmount`.

### 3.7 `transferDepositOwnership` (P-6)

Pure share move (no `total_staked` change, no `vault_token_supply`
change). Rate trivially preserved. Senior-side epoch inheritance is the
load-bearing part (see §2.1.13).

### 3.8 `_requireValidCollateralAsset` (P-20)

```
_requireValidCollateralAsset(asset):
    if config.collateral_contract == 0: return        // fail-open in bootstrap
    if ¬ICollateral(...).isValidCollateral(asset):
        revert InvalidCollateralAsset(asset)
```

Wired at the head of `enterVault`, `addRevenue`, `requestTrancheUpdate`
(both sides), `repayUserDebt`, `transferDepositOwnership`. Closes the
"ghost-tranche" inflation path that combined `addRevenue` on an
unknown asset with `exitVault` payout.

---

## 4. LtvDisco mechanics

### 4.1 BACKING_DEPOSITS shape

```
struct BackingDeposit {
    address user;
    // manager field DELETED — docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23
    address depositor;        // for clawback (acquisition)
    address revenueDestination;  // 0 ⇒ default to user
    uint256 vaultTokens;
    uint256 lastClaimedAt;
    uint256 startTime;
    bool    exists;
}
key := keccak256(abi.encode(asset, slot, user, depositId))
```

### 4.2 Per-asset model

**Q83: superseded by the per-slot model of §4.10.** The asset-level totals
remain as sums over the slots:

```
assetTotalMbrn[asset]            == Σ_s _slots[asset][s].mbrn
assetTotalVT[asset]              == Σ_s _slots[asset][s].vt        (live epochs)
effective_balance(deposit)       := d.vaultTokens × slot.mbrn / slot.vt   (0 if its epoch was wiped)
effective_balance(user, asset)   := Σ over the user's deposits (≤ 100)
```

`depositLossIndex[asset]` and `λ` are **[deprecated]** (deleted).

### 4.2bis Fee-sacrifice fold-back — `_claimRevenueInternal` STEP 3.5 (owner design 2026-08-20)

Full spec of the sacrifice election itself lives in
`03-auxiliary-economic.md` §6.4bis; this is the LtvDisco-side payout
mechanics. `_sacrificeOf(user, class_)` (`LtvDisco.sol:1330-1338`) is
the ratio lookup every fee leg in `_claimRevenueInternal`
(`LtvDisco.sol:1343-1519`) consults, zero when
`pointsSystemContract == address(0)` (sacrifice then has no effect,
matching the points credits themselves being skipped):

```solidity
function _sacrificeOf(address user, PointsSystem.Class class_)
    internal view returns (uint256)
{
    address ps = pointsSystemContract;
    if (ps == address(0)) return 0;
    return IPointsAwardable(ps).sacrificeRatioWad(user, class_);
}
```

Three legs each pay `(1 − r)` of their own fee and accumulate the
forgone `r` share into a running `sacrificed` total, while the
**points award keeps passing the FULL pre-sacrifice fee** — the
`(1 + r)` multiplier is applied inside `PointsSystem._accrueFee` off
the same election state, so the fee actually given up and the boost
actually collected can never diverge (the atomic-consistency argument,
§6.4bis):

The former **STEP — manager fee** is DELETED (docs/CURATOR-INCENTIVE-ALIGNMENT.md
§6, RULED 2026-08-23 — per-user manager machinery removed; `awardManagerFee`
gone). The claim flow is now STEP 1 (user share) → STEP 2 (affiliate split)
→ STEP 3 (depositor residual) → STEP 3.5 (sacrifice fold-back) → STEP 4
(post-actions):

```
// STEP 2 — affiliate split, per affiliate row:
affPayout  := each − mulRatio(each, _sacrificeOf(aff, Class.Lender), 1e18)
sacrificed += each − affPayout
cdt.safeTransfer(aff, affPayout)                        // if affPayout > 0
awardAffiliateFee(aff, each, Class.Lender)               // FULL fee, best-effort

// STEP 3 — residual to the depositor:
userPayout := userAmount − mulRatio(userAmount, _sacrificeOf(user, Class.Lender), 1e18)
sacrificed += userAmount − userPayout
cdt.safeTransfer(recipient, userPayout)                 // if userPayout > 0
awardLenderRevenue(user, userAmount)                     // FULL amount, best-effort

// STEP 3.5 — fold-back:
if sacrificed > 0:
    revenuePoolOf[asset] += sacrificed
    emit RevenueSacrificed(asset, sacrificed)
```

**Ordering is load-bearing**: STEP 3.5 runs AFTER every leg's share of
`claimed` has already been computed from the PRE-fold-back
`revenuePoolOf[asset]`, so folding the sacrificed amount back cannot
distort the split it was computed from. Donation semantics — the
sacrificer's own future claims get only their own small pro-rata slice
of what they gave up, same as any other depositor of the asset; the
rest boosts everyone else's `revenuePoolOf[asset] / assetTotalVT[asset]`
rate. This is the LtvDisco instance of the general "forgone fees boost
others at the payer's own pool" rule (§6.4bis).

### 4.3 `queueAuction` reservation flow (BD §2.1)

```
_queueAuctionInternal(asset, residual) → reservedCdt:
    require ¬assetAuction[asset].active                                 // STEP 1
    snapshot    := assetTotalMbrn[asset]                                // STEP 2
    reservedCdt := min(residual, snapshot)                              // 1:1 parity cap
    if reservedCdt == 0: return 0                                       // STEP 2b (R137): no row, no freeze
    assetAuction[asset] := {                                            // STEP 3
        mbrnUnderAssetSnapshot = snapshot,
        mbrnAllocated          = reservedCdt,                           // == reservedCdt at parity
        mbrnUsed               = 0,
        cdtFulfilled           = 0,
        reservedCdt            = reservedCdt,
        active                 = true                                    // ★ freeze
    }
    if auctionContract != 0:                                            // reservedCdt > 0 here
        IAuctionForLtvDisco(auctionContract).startMBRNSale(             // STEP 4
            reservedCdt, asset, reservedCdt)
```

**STEP 2b (R137).** The freeze is lifted only by the Auction, when the sale
of STEP 4 ends (§4.4). A sale is opened only for a reservation above 0. So a
freeze with a reservation of 0 could never be lifted: the code before Q101
set it, and the asset's Disco then refused every deposit, exit and move for
ever. Now a queue with nothing to reserve changes no state, and the row of an
earlier, finished auction stays as it was. The Cdp passes the whole residual
to the next sink. A deployment with no Auction wired on the Disco would still
freeze with no sale; the deploy gate requires that wiring
(`DeployFullSystem._assertConformance`).

`mbrnAllocated == reservedCdt` at parity — this is the
**dual hard-cap binding** later enforced in `sendMBRNForSale`.

### 4.4 `clearBadDebtFreeze` (Auction → Disco)

```
clearBadDebtFreeze(asset, cdtFulfilled):
    if ¬a.active:                                                   // idempotent
        emit AuctionFreezeLifted(asset, a.reservedCdt, cdtFulfilled, 0)
        return
    a.cdtFulfilled := cdtFulfilled
    a.active       := false                                         // single LIFT
    shortfall      := max(0, a.reservedCdt − cdtFulfilled)
    emit AuctionFreezeLifted
```

**Spec divergence (BD §2.3):** Disco does NOT re-issue the
`handleAuctionShortfall` call here. The Auction's `_terminateAsset`
owns that handoff. Without this divergence the shortfall would
double-count on covered paths and double-call CDP on others
(LTV-C-01 / LTVP-C-01 fix).

### 4.5 Rate-assurance pattern

Q83: the hook is PER SLOT (Rust `RATE_ASSURANCE` is keyed `(asset, slot)`,
`state.rs:33-34`).

```
_assertSlotRate(asset, p):                       // p = _slots[asset][slot]
    if p.vt == 0: p.lastRate := 0; return
    rate := p.mbrn × 1e18 / p.vt
    if rate < p.lastRate:
        revert VtRateDecreased(asset, p.lastRate, rate)
    p.lastRate := rate
```

Called at the tail of `submitDeposit`, `completeUnstake`,
`acquisitionUnstake` and (for both pools) `_moveDepositSlot`. The one legal
decrease — a slash — writes the new baseline itself in `sendMBRNForSale`.
`_assertVTRateNonDecreasing` and `lastVTRate` are **[deprecated]**; the
"10 wired paths" list below is historical.

**Pass-B-C-3:** removed the unmotivated `rate > 100 × DECIMAL_FRACTIONAL`
ceiling that confused units (MBRN/VT ratio is not an interest rate)
and contradicted the monotone-non-decreasing predicate.

Wired into 10 production paths (per `:L1742-L1747` NatSpec):
`submitDeposit`, `requestUnstake`, `completeUnstake`,
`acquisitionUnstake`, `addRevenue`, `addExcessYield`,
`claimRevenueForUser`, `addBadDebt`, `sendMBRNForSale`,
`addDepositTokenRevenue`.

### 4.6 Managed-deposit cap (Pass-B C-2) — DELETED

**DELETED** (docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23 —
per-user manager machinery removed from the base organs; all per-user
management consolidates into wrapper-vault families). The
`MAX_MANAGED_DEPOSITS_PER_MANAGER` constant, the `_attachManager` /
`_detachManager` helpers, and the `_managedDepositKeys` /
`_managedDepositPresent` mappings they guarded no longer exist.

### 4.7 Affiliate self-relabel block (Pass-B C-1)

```
setAffiliate(user, affiliate, label):
    if affiliate == 0: revert ZeroAmount
    if affiliate == user: revert AffiliateSelfRelabel       // ★ Pass-B-C-1
    ...
```

Closes the drain where a user re-routed `config.affiliateFee × claimed`
back to themselves via `claimRevenueForUser`'s affiliate split.

### 4.8 Rate-ceiling removal (Pass-B C-3)

Documented above (4.5). The audit citation is in
`TRACK2C-LTVDISCO-MAJORS.md §3`.

### 4.9 `sendMBRNForSale` (auction hard-cap; called by Auction)

```
sendMBRNForSale(asset, mbrnAmount, buyer):
    require msg.sender == auctionContract                             // STEP 1
    require assetAuction[asset].active
    require mbrnAmount > 0

    newUsed := a.mbrnUsed + mbrnAmount                                 // STEP 2
    require newUsed ≤ a.mbrnAllocated                                   // ★ hard cap 1
    require newUsed ≤ a.mbrnUnderAssetSnapshot                          // ★ hard cap 2 (defense-in-depth)
    a.mbrnUsed := newUsed

    // STEP 3 (Q83): SLOT-ORDERED slash — highest occupied slot first
    _ltvCheckpoint(asset)
    remaining := mbrnAmount
    for s from MAX_DISCO_SLOT down to 1 while remaining > 0, slots in slotBitmap only:
        take := min(remaining, slot[s].mbrn)
        slot[s].mbrn -= take                     // via _setSlotMbrn: totals, numerator, bitmap
        remaining   -= take
        if slot[s].vt > 0 and (slot[s].mbrn == 0 or slot[s].mbrn × 1e9 < slot[s].vt):
            _epochEndRevPerVt[asset][s][epoch] := slot[s].revPerVt      // wipe
            assetTotalVT -= slot[s].vt; slot[s].vt := 0; slot[s].epoch += 1
        else: slot[s].lastRate := new rate
        emit SlotSlashed(asset, s, take, wiped)
    require remaining == 0

    // STEP 4: external (CEI)
    mbrn.safeTransfer(buyer, mbrnAmount)
    emit MBRNSentForSale(asset, buyer, mbrnAmount, assetTotalMbrn[asset])

    // STEP 5: drop the reading if the asset fell below the supply floor
    _ltvReseat(asset)
```

### 4.10 LTV slot ladder (Q83 / defect R57)

Owner ruling 2026-11-13 ("Disco obviously needs to be fixed"). Memo:
`docs/Q83-DISCO-LTV-SLOTS-DESIGN.md`. Rust: `contracts/ltv_disco/src/execute.rs`
(`create_queue :211-287`, `submit_deposit :366-578`, `move_deposit :923-1108`,
`calculate_slot_weights :133-204`, `add_bad_debt :1755-1838`), `query.rs:613-647`.
Quint: `organs/ltv_disco.qnt:13-20, :243-257, :1181-1300`.

```
slot                    — LTV vote in whole percent, 1..MAX_DISCO_SLOT (100; R134)
SlotPool{mbrn, vt, revPerVt, lastRate, epoch}   per (asset, slot)

deposit:   vt := amount × p.vt / p.mbrn  (1:1 if p.vt == 0);  p.vt += vt; p.mbrn += amount
redeem:    mbrn := vt × p.mbrn / p.vt                          (floor, pool-favouring)
target:    ltvWeightedMbrn × 1e16 / assetTotalMbrn             (0 below the supply floor)
reading:   glide(applied, target, now − checkpointAt), |move| ≤ 5pp × dt / 14d
           checkpoint BEFORE every change of slot MBRN / floor / band; reseat AFTER
           first reading seeded at Collateral.currentMaxLTV(asset) (= temp_ltv)
           inside the Collateral onboarding window: checkpointAt := window end, so the
           reading is HELD at temp_ltv until the window ends (no banked allowance, R70);
           `_bootstrapAsset` pins an already-seeded reading the same way
move up:   immediate, whole deposit, src pool rate → dst pool rate
move down: requestLowerLTVMove → ltvSwitchingPeriod → executeLowerLTVMove (window);
           stake stays in the source slot for the LTV and the slash until executed
slash:     highest occupied slot first (§4.9 STEP 3); wiped slot ⇒ epoch += 1
revenue:   share(slot) = (√(above + mbrn) − √above) / √total,  above = MBRN in higher slots
           p.revPerVt += share × 1e27 / p.vt;  claim = Σ deposits vt × (acc − snapshot) / 1e27
stake:     _stakeOf(user, asset) = Σ deposits effective MBRN (net of depositPendingVt for votes)
```

PORT DIVERGENCES (register: `03-KNOWN-BY-DESIGN.md` "LtvDisco LTV slots"):
(1) the revenue split applies the Rust `1/√(deposits above)` curve per token,
not per slot — the Rust per-slot weight lets a dust slot take a full slot
weight; (2) the reading is rate-limited inside LtvDisco (5 pp / 14 d, the
owner-ruled LTV change cap of 2026-09-22, which lives in `Collateral` on
`master` and is absent from this line); (3) moves take the whole deposit (the
key stays stable); (4) `depositOnBehalf` maps slot 0 to the neutral slot;
(5) the slash is applied per auction fill, where the port already slashed
(Rust slashes at `add_bad_debt`).

---

## 5. RevenueDistributor cascade

### 5.1 Four-way split

```
require disco_ratio + junior_ratio + senior_ratio + reserve_ratio == 1e18
require each ratio ≤ MAX_REVDIST_PERCENTAGE = 50%
```

Per `distribute(asset)`:

```
reservePortion := amount × s.reserve_ratio / 1e18
discoPortion   := amount × s.disco_ratio   / 1e18
juniorPortion  := amount × s.junior_ratio  / 1e18
seniorPortion  := amount − reservePortion − discoPortion − juniorPortion
```

Conservation: `reservePortion + discoPortion + juniorPortion + seniorPortion ≡ amount`.

### 5.2 Disco routing (unconditional)

```
if discoPortion > 0 ∧ discoExcessYield != 0:
    cdt.safeTransfer(discoExcessYield, discoPortion)
    discoExcessYield.addExcessYield(asset, discoPortion)
else:
    // Disco target unwired — disco-bound CDT stays in RevDist; TodoDiscoUnset emitted.
```

**REMEDIATION (RevDist lender-pool cleanup).** The previous "lender route"
branch (route the disco-portion to off-chain lenders when
`lendersFor[asset] > 0`) is deleted. Lenders are not a separate
destination in this port; the disco-portion always routes unconditionally
to Disco. The `ILenderCountSource` interface, the `lendingPool` storage,
the `lendersFor(asset)` view, and the matching `LendingPoolUpdated` event
are all gone.

### 5.3 Bad-debt-active inhibit

```
if badDebtActive:
    emit EpochAccumulated(asset, amount); return 0
```

While `badDebtActive`, all revenue accumulates in
`epochRevenueAccumulation[asset]` for later sweep. CDP-only toggle via
`toggleBadDebtFulfillment`. Quint:171-172.

### 5.4 `absorbFromReserve` (cascade step 1)

```
absorbFromReserve(amount):                                  // onlyCdp, nonReentrant
    absorbed := min(amount, reserveAccumulation, cdt.balanceOf(this))
    reserveAccumulation -= absorbed
    burn(this, absorbed)
```

R-5 clamp on `balanceOf(this)` is defense-in-depth — R-1 closed the
inflation vector (`recordRevenue` allowlist).

### 5.5 Senior-haircut refill from future revenue (BD §5)

`distribute` STEP D-6: calls `transmuter.refillSeniorClaim(asset,
seniorPortion)` **BEFORE** the normal senior credit. The consumed
amount flows to the haircut claim FIFO; the remainder flows via
`ITransmuterAddRevenue.addRevenue(asset, junior=false)`. Order matters:
§5.2 mandates haircut-refill is FIFO-prioritized over new senior epoch
earnings.

### 5.6 `forceApprove` before refill / credit (Track 2.D fix)

The Transmuter pulls via `safeTransferFrom`; without
`cdt.forceApprove(transmuter, seniorPortion)` at `:L471`, the pull
silently returns 0. Allowance is cleared afterward
(`forceApprove(transmuter, 0)` at `:L476`).

The same pattern applies in `_creditTrancheRevenue` (`:L738`) for
junior + senior credits, then again in Auction's `fulfillBadDebt`
(`:L631`) for the burn site.

### 5.7 `recordRevenue` allowlist (R-1 / RDP-1)

```
if msg.sender != cdpContract ∧ ¬revenueSources[msg.sender]:
    revert NotAuthorized(msg.sender)
```

Allow-listed members: Auction (after `setRevenueSource(auctionAddr, true)`),
Debt, Acquisition. CDP is implicitly allowed.

---

## 6. Auction (FeeAuction + MBRN sale)

### 6.1 Two-auction model

```
feeAuctions: map[bytes32 denom → FeeAuction]                 // ad-hoc per-fee
mbrnSale   : MBRNSale (singleton, sentinel-flagged)
saleAssets : bytes32[]                                       // allocation index
saleAlloc  : map[bytes32 → AssetBadDebtAllocation]
saleAssetActive : map[bytes32 → bool]
```

### 6.2 `swapForFee` → RevenueDistributor (AUC-D-01)

After `Tokenfactory.pull(cdt, msg.sender, this, paid)` and the fee-asset
push, `paid` CDT routes to `revenueRouter` via `safeTransfer +
recordRevenue` when the router is wired. While it is UNWIRED (pre-launch
legacy mode), `paid` is accumulated per-denom in `heldProceeds[denom]`
(keys tracked in `_heldDenoms`); when the router is wired at `initialize`,
`_sweepHeldProceedsToRouter` forwards every held denom to it (same
`safeTransfer + recordRevenue` pattern). `sweepCdtTo` reverts with
`RouterAlreadyWired` once a router is wired — together this means no swap
proceeds are ever left for an admin sweep (AUC-D-01 completed).

### 6.3 `fulfillBadDebt` → `Debt.burnAgainstBadDebt` (A-D-09)

```
applied := min(sentCdt, outstanding)
Tokenfactory.pull(cdt, msg.sender, this, applied)
alloc.cdtFulfilled    += applied
mbrnSale.cdtFulfilled += applied
if debtBurnSite != 0:
    cdt.forceApprove(debtBurnSite, applied)
    debtBurnSite.burnAgainstBadDebt(applied)           // ★ A-D-09 routing
    cdt.forceApprove(debtBurnSite, 0)
```

Burned CDT decrements `Debt.cdt_minted`, closing the
post-fulfillment conservation gap.

### 6.4 Recursive BuySuppliedMBRN bounded loop (AUC-Mn-02)

```
buySuppliedMBRN(depth=0, buyerOverride=0, sentCdt):
    pull sentCdt from msg.sender               // top-level only
    (mbrnPaid, cdtUsed) := _buy(0, buyer, sentCdt)
    carry := sentCdt − cdtUsed
    nextDepth := 1
    while carry > 0 ∧ nextDepth ≤ MAX_BUY_RECURSION_DEPTH=3
                    ∧ mbrnSaleActive
                    ∧ _firstActiveAsset() != 0:
        (stepMbrn, stepCdt) := _buy(nextDepth, buyer, carry)
        if stepCdt == 0: break                // defensive against dust
        carry      -= stepCdt
        nextDepth  += 1
    if carry > 0: cdt.safeTransfer(buyer, carry)
```

The previous external self-call shape was replaced by an internal
loop — closes the nonReentrant-self-collision and removes a reentry
surface; the `buyerOverride`/`SelfCallRequired` guard remains for ABI
back-compat (functionally dead).

### 6.5 Hard-cap snapshot invariant

```
mbrn_used ≤ mbrn_allocated ≤ mbrn_under_asset_snapshot       (per BD §2.4)
```

Enforced **twice**:

1. In `Auction._buy` STEP E (`:L797`): `newUsed > alloc.mbrnAllocated
   ⇒ revert MbrnUsedAboveAllocation`.
2. In `LtvDisco.sendMBRNForSale` STEP 2 (`:L1442-L1445`): cap against
   BOTH `mbrnAllocated` AND `mbrnUnderAssetSnapshot`.

### 6.6 `sendMBRNForSale` heavy-comment cleanup (Track 2.D)

The function previously had no `[STEP N]` markers (37 lines, audit grade B).
Track 2.D rewrote with six steps + `WHY:` blocks; see §4.9. Grade B→A.

---

## 7. Cross-organ chains

### 7.1 CDP.liquidate → bad-debt waterfall

```
                                       residual flow
CDP.liquidate(position)
   |
   |── (a) Reserve absorb
   |    RevenueDistributor.absorbFromReserve(amount) → burned CDT against pending_bad_debt
   |
   |── (b) Disco auction queue
   |    LtvDisco.queueAuction(asset, residual_after_a) → reservedCdt
   |        → Auction.startMBRNSale(reservedCdt, asset, reservedCdt)
   |        → assetAuction[asset].active = true (FREEZE on Disco)
   |        → residual_b = residual_after_a − reservedCdt   (immediate flow to step c)
   |
   |── (c) Junior tranche slash
   |    Transmuter.absorbFromJunior(asset, residual_b) → absorbed
   |        → junior.total_staked -= absorbed   (rate drops)
   |
   |── (d) Senior tranche slash
   |    Transmuter.absorbFromSenior(asset, residual_b - absorbed) → (absorbed_s, residual_d)
   |        → senior.total_staked -= absorbed_s
   |        → if residual_d > 0: open haircut epoch (BD §5)
   |
   └── (e) Future revenue → refill haircut FIFO
        RevenueDistributor.distribute(asset) sees seniorPortion
            → Transmuter.refillSeniorClaim(asset, seniorPortion)
                → drains outstandingClaim[oldestOpenEpoch][asset] FIFO
                → pulls CDT from RevDist (forceApprove + safeTransferFrom)
                → seniorRefillEscrow += consumed
            → remainder routed via ITransmuterAddRevenue.addRevenue(asset, junior=false)
        User-initiated:
        Transmuter.claimRefill(asset) → pays out (consumedSoFar × userShare / totalShares − alreadyPaid)
```

### 7.2 Auction termination chain

```
Auction._buy (or fulfillBadDebt) detects mbrnExhausted ∨ cdtCovered
    → _terminateAsset(asset, mbrnAllocated, mbrnUsed, cdtFulfilled)
        → delete saleAlloc[asset]; saleAssetActive[asset] = false
        → emit MBRNSaleTerminated(asset, reservedCdt, cdtFulfilled, shortfall)
        → if shortfall > 0 ∧ cdpShortfallHandler != 0:
              ICdpShortfallHandler.handleAuctionShortfall(asset, shortfall)
                  ↩ CDP re-enters at step (c) with `shortfall` as residual
        → if active asset count == 0:
              _clearMBRNSale()
    → ltvDiscoSink.clearBadDebtFreeze(asset, cdtFulfilled)
        → Disco: a.active = false; emit AuctionFreezeLifted
```

### 7.3 Acquisition deposits → Transmuter tranche + LtvDisco

```
Acquisition acts as recipient for tranche deposits:
    Transmuter.enterVault(effRec = acquisition_contract, ...)
        → acquisitionDepositTotalValue += funds
        → userTranches[acquisition][asset][junior] += newShares

Acquisition routes Disco deposits on behalf of users:
    LtvDisco.depositOnBehalf(asset, slot, amount, recipient, affiliate)
        → backingDeposits.depositor = acquisition_contract (clawback eligible)
        → backingDeposits.user      = recipient

Clawback path:
    LtvDisco.acquisitionUnstake(depositKey, vtAmount)
        → bypasses cooldown, but blocked by per-asset freeze
        → mbrn.safeTransfer(acquisition_contract, payoutMbrn)
```

### 7.4 Senior-haircut refill ⇆ RevenueDistributor

The cross-call surface is:

```
RevenueDistributor.distribute(asset):
    seniorPortion = amount × senior_ratio / 1e18  (+ rounding remainder)
    cdt.forceApprove(transmuter, seniorPortion)
    seniorConsumed = transmuter.refillSeniorClaim(asset, seniorPortion)
                        # ← Transmuter pulls `seniorConsumed` via safeTransferFrom
                        # ← seniorRefillEscrow += seniorConsumed
    cdt.forceApprove(transmuter, 0)
    seniorOut = seniorPortion − seniorConsumed
    if seniorOut > 0:
        _creditTrancheRevenue(asset, seniorOut, false)
            → cdt.forceApprove(transmuter, seniorOut)
            → ITransmuterAddRevenue(transmuter).addRevenue(asset, junior=false, seniorOut)
            → cdt.forceApprove(transmuter, 0)
```

The Transmuter's `seniorRefillEscrow` is **physically held in the
Transmuter** post-pull. RevenueDistributor's `seniorHaircutHeld` is
analytics-only (RDP-3 partial mitigation; integrators must query
`Transmuter.seniorRefillEscrow` for the on-chain held figure).

### 7.5 Share redemption ⇆ RedemptionEngine ⇆ TrancheVault wrapper

```
TrancheVault.redeemForPaired(maxWrapperShares, self, minOut, maxVaults)
    snapshot wrapper totalAssets/totalSupply and seniorNetPre
    cap target by previewRedeem(maxWrapperShares) and seniorNetPre
    → Transmuter.redeemTrancheShares(senior side, bounded VT, self, ...)
        → bound RedemptionEngine.routeRedemption(self, canonical CDT, ...)
        ← (pairedOutNative, canonicalServed, unusedCdt)
      burn only the internal shares representing canonicalServed
      return explicit canonicalServed
    read seniorNetPost
    actualLoss := seniorNetPre - seniorNetPost       // may exceed canonicalServed by inner ceil dust
    wrapperBurn := ceil(actualLoss * (supplyPre + virtualShares) / (assetsPre + 1))
    baseline -= actualLoss; burn self's wrapper shares; assert backing
```

The wrapper recipient is always `msg.sender`, and only its senior Transmuter
position enters this extension. `redemptionCapable()` remains false, so the
wrapper does not join the CuratorVault redemption ladder. Its standard ERC-4626
CDT exits are unchanged, and no pooled junior paired-redemption intent policy is
defined (`contracts/vaults/TrancheVault.sol:420-498,736-740`;
`test/TrancheVaultPairedRedemption.t.sol:193-355`).

---

## 8. Invariants (per contract + cross-contract)

Format: `INV-ID | predicate | enforcement site(s) | runtime/handler`.

### 8.1 Transmuter

| ID                                   | Predicate                                                                 | Site                                | Mode    |
|--------------------------------------|---------------------------------------------------------------------------|-------------------------------------|---------|
| `T-INV-1` tranche-stake conservation | `Σ over (a, j) of ts.total_staked == totalTrancheStaked`                  | every mutator                       | handler |
| `T-INV-2` VT-rate monotone           | post-action `rho(a, j) ≥ rho_pre(a, j)` where `rho = (T + D)/S` with the tithe ledger wired (D = 0 unwired — legacy `T/S`); slash exempt (T-9) | `_assertRateNonDecreasing`          | runtime |
| `T-INV-3` rate-history monotone-time | `rateHistory[i].timestamp + RATE_HISTORY_MIN_INTERVAL_S ≤ rateHistory[i+1].timestamp` | `addToRateHistory` guard  | runtime |
| `T-INV-4` haircut conservation       | `Σ_e outstandingClaim[e][a] + Σ_(u) claimRefilled[u][a] = Σ_e _initialResidualAt[e][a]` | refill paths     | handler |
| `T-INV-5` join-epoch monotone        | `seniorJoinedAtEpoch[a][u] ∈ {0} ∪ {epochId[a]_at_first_entry + 1}`        | enterVault / requestTrancheUpdate / transferDepositOwnership | handler |
| `T-INV-6` intent-budget non-negative | `intentBudget[u][k][a][j] ≥ 0`                                            | _requireIntentCovered debits         | runtime |
| `T-INV-7` `epochId` monotone         | `epochId[a]_t+1 ≥ epochId[a]_t`                                           | `_openHaircutEpoch` only writer      | runtime |
| `T-INV-8` `oldestOpenEpoch` ≤ `epochId` | `oldestOpenEpoch[a] ∈ {0} ∪ [1, epochId[a]]`                            | `_advanceOldestEpoch`               | runtime |
| `T-INV-9` swap-availability          | `cdt.balanceOf(this) ≥ seniorRefillEscrow + totalTrancheStaked` (after swap) | `transmute` STEP 4               | runtime |
| `T-INV-10` affiliate-cap             | `affiliates[u].length ≤ AFFILIATE_LIMIT`                                  | `_addAffiliateFromDeposit`          | runtime |
| `T-INV-11` history-cap               | `transmuteHistory.length ≤ TRANSMUTE_HISTORY_CAP`                         | `_appendTransmuteSnapshot`          | runtime |
| `T-INV-12` tithe-ledger conservation | `Σ claims == T` at all times (`claim_u = vt_u·rho − d_u`, rho = `(T+D)/S`); exits/mints leave rho invariant; losses scale rho by exactly `(T−L)/T`; ledger touches are D-preserving (raw² materialization) | `SacrificeLedger` + `testFuzz_tithe_identities` (§3.3ter) | fuzz+model |
| `T-INV-13` tithe never-overstate | every exit payment ≤ remaining `T` (structural `min(claim, T)` cap); full drain in ANY order conserves value exactly with pool-favoring terminal dust | `onExit`/`onDrawShares` caps (§3.3ter) | runtime+fuzz |
| `T-INV-14` redemption unit conservation | `canonicalServed = pairedOutNative × pairedScale`, `unusedCdt = routed − canonicalServed`, and the Transmuter's CDT balance cannot fall by more than `canonicalServed`; unsolicited donations never increase service or share burn | `redeemTrancheShares` | runtime+regression |
| `T-INV-15` share-only redemption | wallet CDT cannot invoke the Engine; successful service burns no more than the caller-authorized internal shares and zero service burns none | `redeemTrancheShares`, `RedemptionEngine.routeRedemption` | runtime+regression |
| `T-INV-16` dormant paid-yield ownership | before activation only the Transmuter can call the raw allocation/whole-native consumption hooks, and no production Transmuter path reaches them; share changes materialize prior ownership, new entrants start at the current split index, and claims survive wipe/reentry | `SacrificeLedger.recordPaidLenderYield`, `consumePaidLenderYield`, `_setVt` (§3.3quater) | runtime+regression |
| `T-INV-17` paid-yield split conservation | for each `(asset,junior)`, indexed split plus unallocated split equals lifetime native input exactly; zero-supply allocations and per-allocation division residue never migrate, and full-range native input requires no `amount × 1e36` product | `SacrificeLedger.paidLenderYieldConservation` (§3.3quater) | arithmetic+regression |

**Paid-yield verification status.** `test/LenderYieldLedger.t.sol` covers
Transmuter-only auth, current-index entry, transfer/exit/draw ownership,
wipe/reentry survival, isolated asset/tranche keys, fractional carry,
zero-supply and division residue, over-consumption rollback, maximum native
range, and mixed lifecycle conservation. `test/Transmuter.t.sol` confirms the
existing Transmuter share hooks keep the ownership mirror synchronized. These
tests verify dormant ownership arithmetic only; no rate, split, source,
maturity, grace, payment policy, token custody, or production activation is
claimed.

### 8.2 LtvDisco

| ID                                  | Predicate                                                                | Site                                  | Mode    |
|-------------------------------------|--------------------------------------------------------------------------|---------------------------------------|---------|
| `D-INV-1` rate-assurance            | post-action slot `mbrn/vt` rate ≥ prev (a slash re-baselines)           | `_assertSlotRate` (per slot, Q83)     | runtime |
| ~~`D-INV-2` loss-index saturation~~ | **[deprecated]** — the loss index is deleted (Q83)                        | —                                      | —       |
| `D-INV-3` hard-cap snapshot         | `assetAuction[a].mbrnUsed ≤ mbrnAllocated ≤ mbrnUnderAssetSnapshot`       | `sendMBRNForSale` STEP 2               | runtime |
| `D-INV-4` freeze idempotency        | `queueAuction` while `active=true` reverts; `clearBadDebtFreeze` no-op when already lifted | `_queueAuctionInternal`, `clearBadDebtFreeze` | runtime |
| `D-INV-5` per-user deposit cap      | `|_userDepositKeys[u][a]| ≤ 100`                                          | `submitDeposit`                        | runtime |
| ~~`D-INV-6` per-manager deposit cap~~ | **DELETED** — per-user manager machinery removed (docs/CURATOR-INCENTIVE-ALIGNMENT.md §6, RULED 2026-08-23) | — | — |
| `D-INV-7` affiliate cap             | `|_affiliates[u]| ≤ 10`                                                   | `setAffiliate`                          | runtime |
| `D-INV-8` affiliate self-relabel    | `_affiliates[u][i].affiliateAddress != u`                                 | `setAffiliate` Pass-B-C-1 guard        | runtime |
| `D-INV-9` `assetTotalVT` consistency | `assetTotalVT[a] == Σ over keys k with assetOfDeposit[k]==a of backingDeposits[k].vaultTokens` | submit/unstake/_removeDeposit | handler |
| ~~`D-INV-10` `_userVtTotal` cache~~  | **[deprecated]** — the cache is deleted (Q83); stake is `_stakeOf`       | —                             | —       |
| `D-INV-11` slot sum (Q83)            | `Σ_s _slots[a][s].mbrn == assetTotalMbrn[a]` and `mbrn.balanceOf(disco) == Σ_a assetTotalMbrn[a]` (EQUALITIES) | `_setSlotMbrn` (sole writer) | handler (`invariant_slot_book_is_exact`, `invariant_mbrn_backs_deposit_principal`) |
| `D-INV-12` LTV numerator (Q83)       | `Σ_s s × _slots[a][s].mbrn == ltvWeightedMbrn[a]`; bit `s` of `slotBitmap[a]` ⇔ `_slots[a][s].mbrn > 0` | `_setSlotMbrn` | handler |
| `D-INV-13` target in range (Q83)     | `targetAverageLTV(a) == 0 ∨ min occupied slot ≤ target/1e16 ≤ max occupied slot` | `targetAverageLTV` | handler |
| `D-INV-14` reading rate limit (Q83)  | between two reads of an existing reading, `|Δ| ≤ 5pp × Δt / 14d` (both directions) | `_glide`, `_ltvCheckpoint` | handler (`invariant_reading_is_rate_limited`) |
| `D-INV-15` revenue backing (Q83)     | `cdt.balanceOf(disco) == Σ revenuePoolOf − Σ revenueClaimedOf ≥ Σ pendingRevenueOf` | `_distributeRevenue`, `_claimRevenueInternal` | handler |
| `D-INV-16` a freeze has a lifter (R137) | `assetAuction[a].active ⇒ reservedCdt > 0`; with the Auction wired, `isAssetFrozen(a) == Auction.isAllocationActive(a)` | `_queueAuctionInternal` STEP 2b, `clearBadDebtFreeze` | runtime + `invariant_frozen_asset_has_a_reservation` |
| `D-INV-17` reservation ledger (R138) | for an existing deposit `depositPendingVt[k] == Σ vaultTokens of its active unstake requests`; a removed deposit has 0 | `requestUnstake`, `completeUnstake`, `_releaseUnstakeRequest`, `_removeDeposit` | `invariant_T6_reservation_equalsLiveRequests`, with no excluded shape (R139 fixed: the handler forces two requests on one deposit in one block) |
| `D-INV-18` request keys (R139) | no two calls of `requestUnstake` return the same key, so no `unstakeRequests` row is overwritten while active | `requestUnstake` STEP 4 (`_unstakeRequestNonce`) | `invariant_T6_everyRequestHasItsOwnKey`; `test/regression/R139SameBlockUnstakeRequests.t.sol` |

### 8.3 RevenueDistributor

| ID                                   | Predicate                                                            | Site                                | Mode    |
|--------------------------------------|----------------------------------------------------------------------|-------------------------------------|---------|
| `R-INV-1` split-sums-to-one          | `Σ ratios == DECIMAL_FRACTIONAL`                                     | `_validateSplit`, `_checkInvariants`| runtime |
| `R-INV-2` per-component cap          | `each ratio ≤ MAX_REVDIST_PERCENTAGE`                                | `_validateSplit`                     | runtime |
| `R-INV-3` no-unilateral-capital-loss | composite: ratios bounded + owner ≠ governance                       | `_checkInvariants`                   | runtime |
| `R-INV-4` reserve non-neg            | `reserveAccumulation ≥ 0`                                            | `_checkInvariants`                   | runtime |
| `R-INV-5` window-monotone            | `lastDistributionTime` only advances                                 | `distribute` writes                  | runtime |
| `R-INV-6` accumulator zeroing        | `distribute` zeros `epochRevenueAccumulation[asset]` BEFORE external | STEP D-5 (CEI)                       | runtime |
| `R-INV-7` allowance hygiene          | `cdt.allowance(this, transmuter) == 0` outside critical region        | `_creditTrancheRevenue` / distribute STEP D-6 | runtime |
| `R-INV-8` owner ≠ governance         | `owner != governance`                                                | `_checkInvariants`                   | runtime |

### 8.4 Auction

| ID                                  | Predicate                                                            | Site                                | Mode    |
|-------------------------------------|----------------------------------------------------------------------|-------------------------------------|---------|
| `A-INV-1` no-CDT-in-fee-auctions    | `feeAuctions[config.cdtDenom].exists == false`                       | `_checkInvariants`                   | runtime |
| `A-INV-2` mbrn-sale-summed-consistent | `mbrnSaleActive ⇒ mbrnSale.cdtFulfilled ≤ mbrnSale.maxCdt`         | `_checkInvariants`                   | runtime |
| `A-INV-3` mbrn-sale-allocations-consistent | `∀a: alloc.mbrnUsed ≤ alloc.mbrnAllocated ∧ alloc.cdtFulfilled ≤ alloc.cdtBadDebt` | `_buy` STEP E + `fulfillBadDebt` clamp | handler |
| `A-INV-4` discount bounds           | `initialDiscount ∈ [1e16, 1e17]`, `discountIncrease ∈ [1e16, 5e16]`, `timeframe_s ∈ [10, 300]` | `_validateConfig` | runtime |
| `A-INV-5` recursion depth bound     | `depth ≤ MAX_BUY_RECURSION_DEPTH`                                    | `buySuppliedMBRN`                     | runtime |
| `A-INV-6` discount-cap saturation   | `_getDiscountRatio(...) ≤ DISCOUNT_CAP = 99e16`                       | `_getDiscountRatio`                   | runtime |
| `A-INV-7` proceeds-router monopoly  | `revenueRouter != 0 ⇒ sweepCdtTo reverts`                            | `sweepCdtTo`                          | runtime |

### 8.5 Cross-contract

| ID                                  | Predicate                                                                                              |
|-------------------------------------|--------------------------------------------------------------------------------------------------------|
| `X-INV-1` hard-cap dual-binding     | `Auction.alloc.mbrnAllocated == Disco.assetAuction[asset].mbrnAllocated` post-queue                    |
| `X-INV-2` freeze-symmetry            | `Disco.assetAuction[a].active ⇔ Auction.saleAssetActive[a] (within sale life)`                         |
| `X-INV-3` shortfall single-path     | `Auction._terminateAsset` issues exactly one `handleAuctionShortfall` per asset (Disco does NOT)        |
| `X-INV-4` haircut conservation E2E  | `RevDist.seniorHaircutHeldFor[a] ≥ Σ refills consumed; Transmuter.seniorRefillEscrow ≥ Σ owed_but_unpaid` |
| `X-INV-5` no-mint-of-MBRN           | Auction transfers MBRN sourced from Disco only; never `mint`                                            |
| `X-INV-6` reserve-single-exit       | `RevenueDistributor.reserveAccumulation` decreases only via `absorbFromReserve` (CDP-only)              |
| `X-INV-7` recordRevenue allowlist   | `RevenueDistributor.recordRevenue` callable only by CDP or `revenueSources[]`                          |
| `X-INV-8` empty-lender routing      | `lendersFor[a] == 0 ⇒ discoPortion lands on discoExcessYield (or TODO event when unwired)`             |
| `X-INV-9` bad-debt-active inhibit   | `RevDist.badDebtActive ⇒ distribute is no-op`                                                          |
| `X-INV-10` paired-revenue custody   | `Transmuter.pairedAsset.balanceOf(Transmuter) ≥ unallocatedPairedRevenue`, and ordinary paired egress sees only the balance above that reserve |

---

## 9. Critical bug-fixes — REMEDIATION reference

Every `REMEDIATION (X)` marker in source, mapped to audit finding + fix mechanism.

| ID                 | Source marker                                            | Mechanism                                                                            |
|--------------------|----------------------------------------------------------|--------------------------------------------------------------------------------------|
| **Transmuter**     |                                                          |                                                                                      |
| `P-1`              | `transmute` introduction (`:L1102`)                       | Port the CDT↔paired swap missing from prior port; 1:1 + usage_fee + send_swap_fee.   |
| `P-3`              | `repayUserDebt` (`:L1334`)                                 | Burn shares directly (no intent-gate detour) + `ICdpRepay.repay` + refund forwarding. |
| `P-6`              | `transferDepositOwnership` (`:L1478`)                      | Peer-to-peer share move + sender-epoch inheritance on senior side.                   |
| `P-7`              | `affiliates[]` cap (`:L177`)                               | `AFFILIATE_LIMIT = 10` per user.                                                      |
| `P-8`              | `assignBadDebt` (`:L609`)                                  | `onlyCdp` (Rust permitted any caller).                                                |
| `P-9` / `P-10`     | `transmuteHistory[]`, `volumeHistory[]`                    | Cap at 200 / 365 with FIFO eviction.                                                  |
| `P-17`             | epoch cursors                                              | `lastClaimedEpoch`, `lastMaterializedEpoch` per (user, asset).                        |
| `P-19` / `B-2`     | `transmute` STEP 4 (`:L1201`)                              | `cdtAvail = cdtBal − (seniorRefillEscrow + totalTrancheStaked)`.                      |
| `P-20`             | `_requireValidCollateralAsset` (`:L2065`)                  | Reject ghost-asset entry on `enterVault`, `addRevenue`, etc.                          |
| `T-1`              | `requestTrancheUpdate` (`:L1599`)                          | Mutate BOTH user share map and tranche supply by same delta. SUPERSEDED by R40 (2026-10-13): moves are by value, delayed. |
| `T-2`              | `claimRefill` cursor (`:L702`)                             | `MAX_EPOCHS_PER_CALL = 64` gas bound.                                                 |
| `T-3`              | `_materializeSeniorSnapshots` (`:L806`)                   | Lazy snapshot before any senior-share reduction.                                       |
| `T-4` / `P-2`      | `intentBudget` (`:L242`)                                   | Quint `tranche_entry_covered` predicate on-chain.                                     |
| `T-5`              | `refillSeniorClaim` CEI (`:L655`)                          | Pull CDT after state-mutation.                                                        |
| `T-7`              | `enterVault` STEP 4 (`:L889`)                              | Pre-check sum BEFORE pulling tokens.                                                  |
| `T-9`              | post-mutation snapshot                                     | Slash paths take the rate-witness AFTER mutation (vacuous-by-design).                 |
| `T-10`             | `exitVault` STEP 3.last (`:L1061`)                         | Reset `seniorJoinedAtEpoch` on full senior exit.                                      |
| `T-11`             | `pruneExpiredIntent` (`:L1853`)                            | Idempotent missing.                                                                   |
| `T-13`             | `userPrincipalBase` decrement                              | Keep base in sync with active stake.                                                  |
| **LtvDisco**       |                                                          |                                                                                      |
| `Pass-B-C-1`       | `setAffiliate` STEP 0 (`:L1976`)                           | `revert AffiliateSelfRelabel` when `affiliate == user`.                               |
| ~~`Pass-B-C-2`~~   | ~~`_attachManager`~~                                       | **DELETED** — `MAX_MANAGED_DEPOSITS_PER_MANAGER` + `_attachManager` removed with the per-user manager machinery (§6, RULED 2026-08-23). |
| `Pass-B-C-3`       | `_assertVTRateNonDecreasing` (`:L1753`)                    | Remove unmotivated `100×` ceiling; align with Rust monotone-only.                     |
| `LTV-C-01` / `LTVP-C-01` | `clearBadDebtFreeze` (`:L1519`)                       | LIFT-ONLY; CDP shortfall owned by Auction.                                            |
| `LTV-C-02` / `LTVP-C-02` | `submitDeposit` STEP 2 (`:L646`)                       | Mint VT with `(1−λ)` scaling so fresh deposit lands 1:1 effective.                    |
| `LTV-M-01` / `LTVP-M-08` | `addExcessYield` (`:L1275`)                            | Pull CDT (no longer accumulator-only).                                                |
| `LTV-M-03` / `LTVP-M-09` | `queryAverageLTV` floor (`:L1566`)                     | `raw < max(assetLtvSupplyFloor, MIN_DISCO_LTV_SUPPLY=1000e18) ⇒ 0` (hard constant 2026-09-02; per-asset floor may only raise it). |
| `LTV-M-04`         | `_assertVTRateNonDecreasing` auction exempt                 | Re-baseline during auction (slash legitimately drops rate).                            |
| `LTV-Mn-01`        | `_userVtTotal` cache                                       | Eliminate O(n) user-VT loop.                                                          |
| `LTV-Mn-03`        | `compoundClaims` slot removed                              | Storage slot was set but never read; eliminate.                                       |
| `LTVP-Mn-01`       | `requestUnstake` auto-claim (`:L820`)                       | Drain pending revenue before recording request.                                       |
| `LTVP-Mn-03`       | `completeUnstake` remainder check (`:L911`)                 | Reject partial below `minimumDeposit`.                                                 |
| `LTVP-M-01`        | `requestUnstake` emissions vote-lock (`:L804`)              | Block while user has active emissions votes.                                          |
| `LTVP-M-02`        | `completeUnstake` liq cooldown (`:L869`)                    | Block within `unstakingPeriod` of last-liq.                                            |
| `LTVP-M-03`        | `updateDeposit` (`:L1867`)                                  | Owner-only owner/revenue-dest change (manager-rotation path DELETED — §6, 2026-08-23).  |
| `LTVP-M-05`        | `addDepositTokenRevenue` (`:L1294`)                         | MBRN-yield-back-to-depositors path.                                                    |
| `LTVP-M-06`        | `_claimRevenueInternal` (`:L1146`)                          | Affiliate-fee split + PointsSystem credit (manager-fee leg DELETED — §6, 2026-08-23).   |
| `LTVP-M-07`        | `setAffiliate` (`:L1971`) + `removeAffiliate` (`:L2006`)    | Affiliate registry with cap.                                                          |
| ~~`LTVP-Mn-10`~~   | ~~`cleanManagerFee`~~                                       | **DELETED** — per-user manager machinery removed (§6, RULED 2026-08-23).               |
| `LTVP-Mn-11`       | `pruneExpiredUnstakes` (`:L2044`)                           | Permissionless GC. R138: it releases the reservation of each row it removes.         |
| `LTVP-Mn-12`       | `pruneExpiredLTVIntents` (`:L2058`)                         | Permissionless GC.                                                                   |
| **RevenueDistributor** |                                                      |                                                                                      |
| `R-1` / `RDP-1`    | `recordRevenue` allowlist (`:L345`)                         | CDP + `revenueSources[]` only.                                                       |
| `R-2` / `RDP-10`   | `distribute` STEP D-5 (`:L449`)                             | Zero accumulator + `nonReentrant` BEFORE external calls (CEI).                       |
| `R-5`              | `absorbFromReserve` clamp (`:L611`)                         | Clamp absorbed to `cdt.balanceOf(this)`.                                              |
| `R-7`              | `ReentrancyGuard` mixin                                     | Guard `distribute`, `absorbFromReserve`, `recordRevenue`.                              |
| `R-8` / `RDP-9`    | `distribute` STEP D-2 (`:L417`)                             | Enforce dispersal window when set.                                                    |
| `RDP-6`            | `_creditTrancheRevenue(asset, …, false)` (`RevenueDistributor.sol:1056-1075`)          | Push senior remainder via `ITransmuterAddRevenue.addRevenue(asset, junior=false)`.                                      |
| `RDP-7`            | `_creditTrancheRevenue(asset, …, true)` (`RevenueDistributor.sol:1056-1075`)            | Push junior portion via `ITransmuterAddRevenue.addRevenue(asset, junior=true)`.                                        |
| `RDP-20`           | rounding-direction comment (`:L431`)                        | Senior absorbs `amount − rest` remainder.                                              |
| Track 2.D fix      | `cdt.forceApprove(transmuter, …)` (`:L471`)                 | Approve before `refillSeniorClaim` and after-call clear.                              |
| `M1-RD-1`          | `distribute` STEP D-6 + `_creditTrancheRevenue`             | Wrap every Transmuter call in `try/catch`; on revert force-clear the `forceApprove` allowance (defense-in-depth) and emit `SeniorRefillFailed` / `TrancheCreditFailed`; the rest of distribution proceeds. CDT for failed branches stays in RevDist. |
| **Auction**        |                                                          |                                                                                      |
| `AUC-C-01` / `A-D-01` | `feeAssetToken` registry + `swapForFee` (`:L232`, `:L443`) | Pull `paid` CDT + push `payout` fee asset.                                            |
| `AUC-C-02` / `A-D-03` | `_buy` STEP H (`:L824`)                                   | `clearBadDebtFreeze` on BOTH termination edges.                                       |
| `AUC-D-01` (completed) | `swapForFee` STEP 5 + `sweepCdtTo` gate + `_sweepHeldProceedsToRouter` | Route proceeds via RevDist four-way split; gate `sweepCdtTo` on `RouterAlreadyWired`; while unwired, track proceeds per-denom (`heldProceeds`/`_heldDenoms`) and sweep them to the router when it is wired at `initialize` — so no legacy proceeds remain for an admin sweep. Tests: `test_swapForFee_ForwardsProceedsToRevDist`, `test_AUCD01_HeldProceeds_SweptToRouterOnInitialize`. |
| `AUC-M-01` / `A-D-04` | `_clearMBRNSale` (`:L1127`)                                | Lift every per-asset freeze via try/catch before wipe.                                |
| `AUC-M-03` / `A-D-05` | `startAuction` STEP 3 (`:L348`)                            | Pull fee asset from caller (Translation Rule 1).                                      |
| `AUC-Mn-02`        | `buySuppliedMBRN` internal loop (`:L711`)                    | Replace recursive external self-call.                                                |
| `A-D-08`           | `startMBRNSale` accumulate (`:L545`)                         | Top-up existing allocation rather than revert.                                        |
| `A-D-09`           | `fulfillBadDebt` STEP 4 (`:L630`)                            | Forward applied CDT to `Debt.burnAgainstBadDebt`.                                     |

---

## 10. Open follow-ups

### 10.1 Track 2.D `setAuction` / `setRevenueRouter` no-timelock concern

Both setters are `onlyOwner` (no timelock). The audit (Track 2.D §10
"Residual TODOs") flagged that ownership compromise during cascade
window could swap routers mid-flight. Mitigations in place:

- The `setRevenueRouter`/`setDebtBurnSite` writes are atomic — any
  in-progress `swapForFee` / `fulfillBadDebt` either runs entirely
  against the OLD router or, if the setter lands first in a block,
  entirely against the NEW one.
- `nonReentrant` on the externals keeps the swap atomic relative to
  the setter.

Recommended hardening (out-of-scope for current track):

- Promote to timelocked `_applyConfigChange("auction.revenueRouter", ...)`.
- Same for `setLtvDiscoContract`, `setLtvDiscoSink`,
  `setCdpShortfallHandler`, `setDebtBurnSite`, `setFeeAssetToken`.

### 10.2 RevDist `setCdpContract` no-timelock (R-9 deferred)

Documented at `RevenueDistributor.sol:L649-L655` — owner-only setter
consistent with other Phase D wiring. Owner compromise mitigated by
two-step ownership transfer + bad-debt-active gate. Promotion to
timelock is a separate field migration.

### 10.3 RDP-3 analytics-only counters

`RevenueDistributor.seniorHaircutHeld` and `seniorHaircutHeldFor[asset]`
are cumulative-consumed counters — funds are physically held in the
Transmuter post `refillSeniorClaim` pull. The audit recommends removing
these entirely; the port retains them as analytics-only to avoid an ABI
break.

### 10.4 A-D-11 — discount delay-window MBRN bypass (DONE)

`_getDiscountRatio` now skips the discount delay window (`delayS = 0`) when the
contract's `config.desiredAsset == config.mbrnDenom`, applying the configured
delay otherwise — matching Rust `auction/src/contracts.rs:455`
(`config.desired_asset == config.mbrn_denom ? 0 : delay_window*60`). For a MBRN
desired asset the discount ramps immediately from `auctionStart`; for any other
desired asset it stays flat at `initialDiscount` through the delay window.
Regression: `test_AD11_MbrnDesiredAsset_SkipsDelayWindow`. (The broader
oracle-driven dynamic desired-asset selection remains a separate, no-security-
impact parity item — RevDist still owns the final split.)

### 10.5 P-19 — `ensure_deposit_alignment`

`transmute` STEP 4 uses the **conservative** bound `cdtBal −
(seniorRefillEscrow + totalTrancheStaked)`. The proper fix is the
Rust `ensure_deposit_alignment` that enforces `cdt_target_ratio` on
every deposit + maintains a separate `swap_pool_cdt` accumulator
distinct from tranche stake. Tracked as P-19 follow-up.

### 10.6 LtvDisco port elisions

- ~~Slot-vector data (per port plan decision #4) — off-chain only.~~
  REVERSED by Q83 (§4.10). Still not ported: partial moves, `update_queue`
  band changes, inactive-slot revenue exclusion, deposit top-up
  (`docs/Q83-DISCO-LTV-SLOTS-DESIGN.md` §10).
- Compound-swap reply chain (decision #2 + LTV-Mn-03) — synchronous claim.
- ~~Rust time-decay affiliate-fee split — replaced by equal split
  across `_affiliates[user]` (port-side SPEC DIVERGENCE).~~ CLOSED by R77
  (Q93, 2026-11-18): `_claimRevenueInternal` STEP 2 pays each affiliate for
  the part of `[max(first affiliate's time, affiliatePaidAt[user][asset]),
  now]` between its own `timeAffiliated` and the next affiliate's. A
  replaced affiliate earns nothing in later periods. `removeAffiliate`
  keeps the list in time order. Two readings of the Rust are recorded in
  `SPEC_MAP.md` (`Q93.fix.affiliate_time_split`).

### 10.7 RDP-8 lender-share off-chain ledger

When `lendersFor[asset] > 0`, the lender-bound CDT physically remains
in RevenueDistributor with no explicit on-chain claim path. The
integrated Lending pool is expected to ledger off-chain. No per-asset
escrow yet.

---

## 11. Verification obligations

Flat list — `ID | statement | affected | difficulty`.

| ID    | Statement                                                                                            | Affected functions                                              | Difficulty |
|-------|------------------------------------------------------------------------------------------------------|-----------------------------------------------------------------|------------|
| VO-1  | `_assertRateNonDecreasing` holds post every Transmuter mutator (slash exempt; T-9)                   | `enterVault`, `exitVault`, `requestTrancheUpdate`, `addRevenue`, `distributeSwapFees`, `repayUserDebt`, `transferDepositOwnership` | medium |
| VO-2  | `Σ ts.total_staked == totalTrancheStaked` across every state transition — the sum ranges over every `(asset, junior)` key INCLUDING `(GLOBAL_SENIOR, false)` | all Transmuter mutators                                          | medium    |
| VO-3  | `epochId[a]` monotone non-decreasing                                                                  | `_openHaircutEpoch` (sole writer)                                 | trivial   |
| VO-4  | `outstandingClaim[e][a] ≤ _initialResidualAt[e][a]` and decreases only via `refillSeniorClaim`         | `refillSeniorClaim`                                               | easy      |
| VO-5  | `seniorRefillEscrow == Σ (consumed across refills) − Σ (paid via claimRefill)`                       | `refillSeniorClaim`, `claimRefill`                                | hard       |
| VO-6  | `intentBudget` non-negative; debits never exceed credits                                              | `executeSwitch`, `_requireIntentCovered`                          | medium    |
| VO-7  | New senior entrants excluded from earlier-epoch haircut: `joined > e ⇒ entitlement = 0`              | `claimRefill`, `_materializeSeniorSnapshots`                       | medium    |
| VO-8  | `transferDepositOwnership` preserves the senior-side epoch (no `currentEpoch+1` fresh stamp)         | `transferDepositOwnership`                                         | easy      |
| VO-9  | `transmute` paired→CDT cannot reduce `cdt.balanceOf(this)` below `seniorRefillEscrow + totalTrancheStaked` | `transmute`                                                  | medium    |
| VO-10 | RevDist split arithmetic conservation: `reserve + disco + junior + senior ≡ amount` per `distribute`  | `distribute`                                                       | trivial   |
| VO-11 | `recordRevenue` accepts only CDP or `revenueSources[]` members                                        | `recordRevenue`                                                    | trivial   |
| VO-12 | `epochRevenueAccumulation[asset]` zeroed BEFORE any external call (CEI)                              | `distribute`                                                       | easy      |
| VO-13 | `cdt.allowance(this, *)` returns to 0 after every credit/refill call                                 | `_creditTrancheRevenue`, `distribute` STEP D-6, `fulfillBadDebt` STEP 4 | easy |
| VO-14 | `reserveAccumulation` decreases only via `absorbFromReserve` (CDP-only)                              | `absorbFromReserve`                                                 | trivial   |
| VO-15 | `revenueSplit.disco_ratio + junior_ratio + senior_ratio + reserve_ratio == 1e18` (constructor + write) | constructor, `_applyConfigChange("revdist.split")`                | trivial   |
| VO-16 | Disco `assetAuction[a].active` flips true via `_queueAuctionInternal` (only with `reservedCdt > 0`, R137), false via `clearBadDebtFreeze` | `_queueAuctionInternal`, `clearBadDebtFreeze`                       | easy      |
| VO-17 | `_queueAuctionInternal` rejects when `active=true` (idempotent guard)                                 | `_queueAuctionInternal`                                              | trivial   |
| VO-18 | `sendMBRNForSale` dual hard-cap: `newUsed ≤ mbrnAllocated ∧ ≤ mbrnUnderAssetSnapshot`                 | `sendMBRNForSale`                                                    | trivial   |
| ~~VO-19~~ | ~~`depositLossIndex[a]` is monotone non-decreasing and saturates at 1e18~~ **[deprecated — Q83]** | — | — |
| ~~VO-20~~ | ~~`submitDeposit` reverts when `depositLossIndex[a] == 1e18` (`AssetFullySlashed`)~~ **[deprecated — Q83]** | — | — |
| VO-21 | `submitDeposit` mint at the slot rate yields effective balance ∈ `[amount − 1, amount]` (+ the slot's orphan dust, if any) | `submitDeposit` STEP 3 + `_toVt` / `_toMbrn`                          | medium    |
| ~~VO-22~~ | ~~`_userVtTotal[u][a] == Σ …`~~ **[deprecated — Q83]** | — | — |
| ~~VO-23~~ | ~~`_managedDepositKeys[m].length ≤ 256`~~ | **DELETED** — per-user manager machinery removed (§6, RULED 2026-08-23) | — |
| VO-24 | `setAffiliate` reverts when `affiliate == user`                                                       | `setAffiliate`                                                       | trivial   |
| VO-25 | `_assertSlotRate(asset, slot)` after every deposit / unstake / move on the touched slot(s); a slash re-baselines | `submitDeposit`, `completeUnstake`, `acquisitionUnstake`, `_moveDepositSlot` | medium    |
| VO-26 | `assetAuction[a].active ⇒ requestUnstake / completeUnstake / submitDeposit revert`                   | all three sites                                                        | easy      |
| VO-27 | Auction `buySuppliedMBRN` depth bound 3                                                              | `buySuppliedMBRN` while-loop                                          | trivial   |
| VO-28 | Auction `_getDiscountRatio` saturates at `DISCOUNT_CAP = 99e16`                                       | `_getDiscountRatio`                                                   | trivial   |
| VO-29 | Auction `_buy` STEP E hard-cap: `newUsed ≤ alloc.mbrnAllocated`                                       | `_buy`                                                                | trivial   |
| VO-30 | `fulfillBadDebt` over-payment refund: `applied = min(sentCdt, outstanding)`                          | `fulfillBadDebt`                                                       | trivial   |
| VO-31 | `swapForFee` paid CDT lands on `revenueRouter` (when wired)                                          | `swapForFee` STEP 5                                                    | easy      |
| VO-32 | `sweepCdtTo` reverts when `revenueRouter != 0`                                                        | `sweepCdtTo`                                                           | trivial   |
| VO-33 | `_terminateAsset` issues at most one `handleAuctionShortfall` per asset                              | `_terminateAsset`, `clearBadDebtFreeze`                                | medium    |
| VO-34 | `mbrn` never minted; transfers only sourced from Disco's pool                                         | end-to-end Auction + Disco                                             | hard      |
| VO-35 | Cross-contract: `RevDist.seniorHaircutHeldFor[a] == Σ consumed in Transmuter.refillSeniorClaim(a, ·)`  | `distribute` + `refillSeniorClaim`                                     | hard      |
| VO-36 | `RevDist.badDebtActive` toggle owned exclusively by CDP                                               | `toggleBadDebtFulfillment`                                              | trivial   |
| VO-37 | `lendersFor[a] == 0 ⇒ discoPortion routed to `discoExcessYield.addExcessYield`                       | `distribute` STEP D-9                                                   | easy      |
| VO-38 | `Auction.removeAuction` lifts every active freeze before wipe (try/catch tolerant)                    | `_clearMBRNSale`                                                        | medium    |
| VO-39 | `Auction.fulfillBadDebt` burns applied CDT against `Debt.cdt_minted` (when `debtBurnSite` wired)      | `fulfillBadDebt` STEP 4 + `Debt.burnAgainstBadDebt`                     | medium    |
| VO-40 | `Auction.startMBRNSale` accumulates `mbrnAllocated` + `cdtBadDebt` on repeat allocation               | `startMBRNSale`                                                          | trivial   |
| VO-49 | [PORT-ONLY, GS] Senior-layer split conserves: `explicitLoss + gsLoss + residual == amount`, `gsLoss ≤ E`, and for `amount < C`: `gsLoss·C ≤ amount·E < (gsLoss+1)·C` | `_absorbSeniorLayer` (`absorbFromSenior`, `assignBadDebt`) | easy |
| VO-50 | [PORT-ONLY, GS] `Σ_a _gsExposure(a) ≤ trancheStates[GLOBAL_SENIOR][false].total_staked` (no leverage) | `_gsExposure`, `_recordGsWeight` | medium |
| VO-51 | [PORT-ONLY, GS] `_gsWeight` / `_gsWeightTotal` change only on `addRevenue(·, false, ·)` from `config.revenue_distributor` | `addRevenue`, `_recordGsWeight` | trivial |
| VO-52 | [PORT-ONLY, GS] `_gsExposure` never reverts and returns 0 for an onboarding asset | `_gsExposure` | easy |
| VO-53 | Refill paid per epoch never exceeds consumed: `_epochPaidTotal[e][a] ≤ _initialResidualAt[e][a] − outstandingClaim[e][a]`; a senior share mint never changes an existing holder's epoch entitlement | `claimRefill`, `_materializeBeforeMint`, `_creditTranche`, `requestTrancheUpdate` | medium |
| VO-54 | [G1] Every CDT↔paired crossing is value-preserving under `pairedScale`: `enterVault` credits `fundsCdt + fundsPaired·scale`; exit pays `cdtOut + pairedOut·scale ∈ (stake − scale, stake]`; `transmute` `received = cdtIn ? off/scale : off·scale` | `enterVault`, `exitVault`, `_transmuteCore`, `_ensureDepositAlignment`, `_effectiveCdtTargetRatio` | medium |
| VO-46 | [PORT-ONLY, AAW-R3/R4] A production `_bootstrapAsset` (`oracleContract != 0 ∧ v3Factory != 0`) either lands a price route atomically or reverts `BootstrapOracleRouteFailed(asset)` — it NEVER leaves an asset registered on Collateral with no route (no swallowed `setRouteOracle` catch) | `_bootstrapAsset` STEP BA-6 | medium |
| VO-47 | [PORT-ONLY, AAW-R3] STEP BA-7 self-wire fires iff `bytes32(uint160(token)) == asset`; when it fires it calls `Cdp.setAssetToken`, `LiqQueue.addQueue`, `LiquidationEngine.setCollateralToken` (each gated on its wired address) with NO `try/catch`, so any organ revert aborts the whole bootstrap | `_bootstrapAsset` STEP BA-7 | medium |
| VO-48 | [PORT-ONLY, AAW-R3] `setLiqQueueContract` is `onlyOwner` (launch-window); post-renounce `liqQueueContract` is frozen | `setLiqQueueContract` | trivial |
| VO-49 | [PORT-ONLY] `setCuratorRegistry` is set-once and atomically rejects any nonzero RedemptionEngine whose code, paired asset, native decimals, scale, or Transmuter identity does not match | `setCuratorRegistry` | medium |
| VO-50 | [PORT-ONLY] Every share redemption preserves exact native/canonical accounting and refunds sub-native canonical dust; malformed tuples and incomplete paired settlement revert all token, share, exposure, and walk state | `redeemTrancheShares`, `RedemptionEngine.routeRedemption` | hard |
| VO-51 | [PORT-ONLY] Partial/zero service burns only the internal Transmuter shares actually served, while direct wallet CDT cannot authorize the Engine path | `redeemTrancheShares`, `RedemptionEngine.routeRedemption` | medium |
| VO-52 | [PORT-ONLY] TrancheVault's senior-only `redeemForPaired` caps service by the authorized wrapper claim, requires self-recipient, and prices outer burn plus baseline debit from the actual pre/post senior-claim decrease using the pre-call virtual-offset snapshot; full, partial, zero, min-out rollback, and inner ceil-loss cases preserve remaining-holder backing | `TrancheVault.redeemForPaired` | hard |
| VO-53 | [PORT-ONLY] `recordPairedRevenue` is atomic and exact in native paired units, callable only by `transmuterOnlyRevenueSources`, and its RevenueDistributor-only `acceptPairedRevenue` callback remains callable during an outer guarded redemption while unauthorized direct calls still revert | `recordPairedRevenue`, `acceptPairedRevenue`, `redeemTrancheShares` | hard |
| VO-54 | [PORT-ONLY] Physical paired custody always covers `unallocatedPairedRevenue`; every paired egress and free-balance view excludes that reserve | `acceptPairedRevenue`, `_freePairedBalance`, `_assertPairedRevenueBacked` | hard |
| VO-55 | [PORT-ONLY] A redemption-capable vault's AUM credit and paired draw fail closed on a zero, code-less, noncanonical, under-bonded, or under-bridged escrow; the bridge floor is the native-unit ceiling of exact fourteen-day carry at `declaredRate` | `creditAum`, `_requireListedVault`, `enforceCoverage` | hard |
| VO-56 | [PORT-ONLY] Fee-free recall conversion above live draw exposure is callable only by a listed vault recognized by the Registry's live canonical primary CuratorVault factory; listed extra-factory callers cannot move paired assets, CDT, or utilization state | `convertRecallForVault` | hard |
| VO-57 | [PORT-ONLY] Dormant paid lender-yield ownership conserves every upstream-supplied native amount exactly between indexed and permanently unallocated split values; entrants receive only post-entry allocation, every share mutation retains prior ownership, wipe/reentry cannot erase it, and no production path can allocate, consume, or transfer payment before explicit Transmuter activation | `SacrificeLedger.recordPaidLenderYield`, `consumePaidLenderYield`, `_setVt`, `paidLenderYieldConservation` | hard |

**Difficulty key:** trivial = `assert` once on the line; easy = single-function reasoning; medium = invariant across loop iterations or multiple sites; hard = stateful, cross-contract, or requires ghost variables.

---

## 9. W4 — per-vault transmuter draw/retire tracker (HP-12/13/23)

**Artifact:** `Transmuter.sol` implements `ITransmuterDrawTracker`
(`contracts/interfaces/ITransmuterDrawTracker.sol`) — the W2/W4 seam for the
deployment-vault honey-pot model (`docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md`
HP-12/13/14/23/51). PORT-ONLY: no Rust analogue. Tests:
`test/TransmuterDrawTracker.t.sol` (17), plus the liquidation-recall integration
in `test/CuratorRecallRetirement.t.sol`. Consumer: `VenueVault.rebalanceBuffer`
(`contracts/vaults/VenueVault.sol:553`).

### 9.1 State

| Slot | Semantic |
|---|---|
| `address public curatorRegistry` | `ICuratorRegistryMin` (local minimal interface). SET-ONCE via `setCuratorRegistry` (owner-gated; re-point reverts `RegistryAlreadyWired`; zero reverts `ZeroAddress`). While zero, `drawForVault`/`retireForVault` revert `NotWired`. Redemption-capable paired-vault draws resolve `curatorBondEscrow(vault)` and `trackedAum(vault)` and call the canonical escrow's `enforceCoverage`; missing or malformed Registry reads and zero or code-less escrows fail closed. |
| `mapping(address => uint256) public override drawnOf` | Per-vault cumulative GROSS CDT→USDC drawn. Monotone; profits never decrease it (HP-23). |
| `mapping(address => uint256) public override retiredOf` | Per-vault cumulative USDC→CDT retired. Capped by `drawnOf`. |

### 9.2 Shared swap engine

`transmute` and the three vault entrypoints share `_transmuteCore(cdtIn, amount,
recipient, gated, feeExempt, publicPath)`. The public `transmute` calls it with
`(gated=true, feeExempt=false, publicPath=true)` — behaviour unchanged except
the fee source (§9.4). Flags:

- `gated` — apply the STEP-1 CDT→paired restriction (self/CDP). OFF for
  `drawForVault` (registry already authorized; HP-12: a listed vault reaches
  CDT→USDC ONLY through `drawForVault`, never through the public gate).
- `feeExempt` — force zero fee (vault draw + retire; mirrors the CDP exemption).
- `publicPath` — true ⇒ apply the HP-13 utilization-curve fee on `!cdtIn`,
  enforce the STEP-2b monotone LP floor, and increment
  `cumulativePairedSwappedIn`. false ⇒ vault-internal: the retire path is EXEMPT
  from both the floor and the accumulator (HP-23 — budget is `retiredOf ≤ drawnOf`).

### 9.3 Entry points

- **`drawForVault(uint256 cdtIn) → usdcOut`** — auth `_requireListedVault`
  (`NotWired` if unset, `NotListedVault` if not listed). For a primary paired
  vault, auth also requires its factory-bound paired escrow to cover current
  exact tracked AUM under both the five-basis-point bond floor and the exact
  fourteen-day bridge floor at `declaredRate` before any token movement
  (`contracts/Transmuter.sol:2421-2436`;
  `contracts/vaults/CuratorBondEscrow.sol:290-361`). Runs the `cdtIn=true`
  swap fee-exempt: vault transfers CDT in, receives USDC. Bounded by live paired
  balance — partial NOT allowed (`InsufficientPairedBalance` on shortfall; the
  vault checks first, HP-51 direction). `drawnOf[vault] += usdcOut` (1:1,
  fee-exempt ⇒ `usdcOut == CDT converted`). Emits `VaultDrawn`.
- **`retireForVault(uint256 usdcIn) → cdtOut`** — same auth. Reverts
  `RetireExceedsBudget(retiredAfter, drawn)` if `retiredOf + usdcIn > drawnOf`
  (HP-23: external-USDC deposits create no budget). Runs the `!cdtIn` swap
  fee-exempt AND `publicPath=false` (exempt from the STEP-2b floor + accumulator).
  `retiredOf[vault] = retiredAfter`. Per-call invariant assert
  `retiredOf[v] ≤ drawnOf[v]` (`InvariantViolation_RetireGtDraw`). Emits `VaultRetired`.
- **`convertRecallForVault(uint256 pairedIn) → cdtOut`** — fee-free
  `!cdtIn` conversion only for the unencumbered remainder of a canonical
  CuratorVault liquidation recall. In addition to Registry listing, the caller
  must be recognized live by `registry.vaultFactory().isFactoryVault(caller)`;
  a listed extra-factory family reverts `NotPrimaryCuratorVault`. The primary
  factory's recognition set admits ownerless, canonically wired CuratorVaults,
  so this is automatic provenance rather than an admin-managed per-vault list.
  The call does not change `retiredOf` or public utilization accounting.
- **`currentUtilizationFeeWad() → uint256`** — view over §9.4.

The draw coverage gate funds the live φ tripwire. The escrow has a Registry-only
`debitPhi` custody primitive that moves an exact
amount from ordinary bond under its own incident latch, leaves bridge custody
intact, rechecks combined backing, and does not invoke the vault recap callback
(`contracts/vaults/CuratorBondEscrow.sol:496-531`). On a positive
under-avoidance assignment the Engine calls the Registry/facet only when the
vault actually under-serves that assignment; full service never charges φ. A
qualifying incident charges 0.05% of current full tracked AUM, writes the declaration and redemption rank to
the avoidance snapshot, and opens the twelve-hour decrease lock. Underfunding
records `owedPhi` without blocking lender service; new draws and ordinary-bond
withdrawal remain blocked until permissionless exact repayment. Paid value uses
the explicitly authorized paired-only RevenueDistributor route. Bridge advances,
receivables, recovery, and downstream lender allocation remain unimplemented.

### 9.4 HP-13 utilization curve (`_currentUtilizationFeeWad`)

```
u   := cumulativePairedSwappedIn × 1e18 / max(cumulativePairedDeposited, 1)   // WAD, ∈ [0,1] by the STEP-2b floor
fee := baseFee + (MAX_USAGE_FEE − baseFee) × u²                              // u² via mulDiv (u·u/1e18)
```

`baseFee = config.usage_fee`, ceiling `MembraneConstants.MAX_USAGE_FEE`
(`5e16`). Floor `mulRatio` (OZ `mulDiv`, floor rounding). Monotone in `u`;
equals `baseFee` at `u=0` and `MAX_USAGE_FEE` at `u=1`; never exceeds the cap
(`baseFee ≤ MAX_USAGE_FEE` is a config invariant, so `MAX−base ≥ 0`). Applied on
the PUBLIC USDC→CDT path only (`!cdtIn && publicPath`) in place of the flat
`usage_fee`; the CDT→USDC public path does not exist for non-exempt callers, and
LP/vault flows are unaffected. **Reconciliation:** at `u=0` the curve reduces
EXACTLY to the flat `usage_fee`, and `u=0` holds whenever no USDC LP has been
swapped in (`cumulativePairedDeposited==0 ⇒` early-return `baseFee`, else
`swappedIn==0`), so every existing flat-fee fixture stays green — the curve only
diverges upward once the recall budget is being consumed. Cites HP-13 /
`CAPITAL_LOSS_SURFACE.md` HP-A5.

### 9.5 Added invariants

| ID | Statement | Site |
|---|---|---|
| VO-41 | `retiredOf[v] ≤ drawnOf[v]` for every touched vault (per-call assert) | `retireForVault` |
| VO-42 | `drawnOf[v]` / `retiredOf[v]` monotone non-decreasing | `drawForVault`, `retireForVault` |
| VO-43 | `curatorRegistry` write-once (zero → nonzero, never re-pointed) | `setCuratorRegistry` |
| VO-44 | `_currentUtilizationFeeWad()` monotone in `u`, `∈ [usage_fee, MAX_USAGE_FEE]`, `== usage_fee` at `u=0` | `_currentUtilizationFeeWad` |
| VO-45 | Vault retire does NOT increment `cumulativePairedSwappedIn` (accumulator exempt) | `retireForVault` via `_transmuteCore(publicPath=false)` |
| VO-58 | (Q83) `Σ_s _slots[a][s].mbrn == assetTotalMbrn[a]` and `Σ_s s·mbrn == ltvWeightedMbrn[a]` after every mutator (EQUALITY — attacker wants the book ABOVE the slots) | `_setSlotMbrn` (sole writer of slot `mbrn`) |
| VO-59 | (Q83) `targetAverageLTV(a) == floor(Σ_s s·1e16·mbrn_s / Σ_s mbrn_s)` — Rust `query_average_ltvs` (query.rs:613-647) | `targetAverageLTV` |
| VO-60 | (Q83) `queryAverageLTV` at time `t₂` differs from its value at `t₁` by at most `5e16·(t₂−t₁)/14d`, both directions, across any interleaving of mutators; a mutator changes it by 0 in its own block | `_glide`, `_ltvCheckpoint`, `_ltvReseat` |
| VO-61 | (Q83) a slash of `X` leaves each slot with exactly the Rust `add_bad_debt` walk result (highest slot emptied first, execute.rs:1789-1807) and `Σ` reduced by exactly `X` — for ANY number of auctions (closes the additive-index defect, board Q4) | `sendMBRNForSale` STEP 3 |
| VO-62 | (Q83) a deposit under a pending lower-LTV intent is slashed in its SOURCE slot; `executeLowerLTVMove` reverts while `assetAuction[a].active` | `requestLowerLTVMove`, `executeLowerLTVMove`, `_moveDepositSlot` |
| VO-63 | (Q83) `Σ slot shares ≤ amount` and a slot's share depends only on `(above, mbrn, total)` (split-invariance) | `_distributeRevenue` |
| VO-64 | (Q83) a deposit whose slot epoch was wiped has effective balance 0, vote stake 0, and claims exactly the revenue accrued up to the wipe | `_depositMbrn`, `_pendingRevenue`, `_epochEndRevPerVt` |
| VO-65 | (Q83, R70) while `Collateral.isAssetInOnboarding(a)`, `queryAverageLTV(a) == Collateral.assets(a).temp_ltv` (or 0 when that is 0) and `_ltvTrack[a].checkpointAt == onboarding_window_end`; `Collateral.currentMaxLTV(a)` is equal in the last second of the window and the first second after it | `_ltvReseat`, `_ltvPinToOnboarding`, `_ltvElapsed`, `_ltvCheckpoint` |
| VO-66 | (R134) a deposit or a move may ENTER slot `s` iff `1 ≤ s ≤ 100` (and inside the queue band when a queue exists); every slot walk reaches slot 100; `targetAverageLTV ≤ MAX_LTV_HARD_CAP` for any stake distribution | `_requireEnterableSlot`, `_distributeRevenue`, `addDepositTokenRevenue`, `sendMBRNForSale`, `targetAverageLTV`; `test/regression/R134DiscoSlotRange.t.sol` |
| VO-67 | (R136) after any call that changes `backingDeposits[k].vaultTokens`, `depositPendingVt[k]`, `depositSlotOf[k]` or `backingDeposits[k].user`, `_capVoteSync` has run for `k` in the same call (or the call reverted) | the six call sites of `_capVoteSync`; `test/invariants/DiscoCapVotingInvariants.t.sol` T2 |
| VO-68 | (R136) a revert of the hook never reverts the Disco call when at least `CAP_VOTE_HOOK_MIN_GAS` reached the hook; no gas limit lets a `requestUnstake` land while the deposit's stake stays counted | `_capVoteSync`; `test/DiscoCapVoting.t.sol` `test_R136_revertingHook_cannotBlockAnExit_andASyncRepairs`, `test_R136_noGasLimit_keepsLeavingStakeCounted` |
| VO-69 | (R125) `Auction.startMBRNSale` succeeds when called by the LtvDisco from inside `concludeUnsoldBlacklistAuction` | `startMBRNSale`; `test/regression/R125FrozenRouteCascade.t.sol` |
| VO-70 | (R137) `_queueAuctionInternal` with `min(residual, assetTotalMbrn[a]) == 0` returns 0 and changes no storage; `assetAuction[a].active ⇒ assetAuction[a].reservedCdt > 0` after every call | `_queueAuctionInternal`; `test/regression/R137ZeroStakeNoFreeze.t.sol`, `test/invariants/LtvDiscoInvariants.t.sol` `invariant_frozen_asset_has_a_reservation` |
| VO-71 | (R138) every path that deletes an active `unstakeRequests` row without a payout goes through `_releaseUnstakeRequest`; after it, for an existing deposit, `depositPendingVt[k]` fell by `min(depositPendingVt[k], r.vaultTokens)` and `_capVoteSync` ran for `k`; `pruneExpiredUnstakes` removes a row only when `block.timestamp > expireTime` and moves no MBRN | `_cancelUnstake`, `pruneExpiredUnstakes`, `_releaseUnstakeRequest`; `test/regression/R138PruneReleasesReservation.t.sol`, `test/invariants/DiscoCapVotingInvariants.t.sol` T6 and T2 |

---

*End of spec. Next layer: `03-cdp-collateral-liquidation.md`.*
