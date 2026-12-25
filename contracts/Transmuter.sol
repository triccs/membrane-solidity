// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {MembraneAccessControl} from "./lib/AccessControl.sol";
import {MembraneConstants} from "./lib/Constants.sol";
import {Tokenfactory} from "./lib/Tokenfactory.sol";
import {DecimalNormalizer} from "./lib/DecimalNormalizer.sol";
import {ICapController} from "./interfaces/ICapController.sol";
import {ICuratorBondEscrow} from "./interfaces/ICuratorBondEscrow.sol";
import {ITransmuterDrawTracker} from "./interfaces/ITransmuterDrawTracker.sol";
import {IRedemptionEngine} from "./interfaces/IRedemptionEngine.sol";
import {MembraneMath} from "./lib/Math.sol";
import {
    ITransmuterJuniorAbsorber,
    ITransmuterSeniorAbsorber,
    ITransmuterRefill,
    ITransmuterTrancheView,
    ITransmuterAcquisitionView,
    ITransmuterAssignBadDebt,
    ICollateral,
    ICdpRepay
} from "./interfaces/IPhaseD.sol";
import {IPointsAwardable, PointsSystem} from "./PointsSystem.sol";
import {ILiquidityStressIndex} from "./LiquidityStressController.sol";

/// @title  ILtvDiscoBootstrap (Stream 1 / Phase O)
/// @notice Transmuter calls `bootstrapAssetIfNeeded` at the head of
///         `enterVault` so a first capital-at-risk deposit triggers
///         permissionless onboarding (AUTONOMOUS_COLLATERAL §7).
interface ILtvDiscoBootstrap {
    function bootstrapAssetIfNeeded(bytes32 asset) external;
}

/// @title  ICuratorRegistryMin (W4 / HP-12)
/// @notice Minimal read the Transmuter needs to authorize the per-vault
///         draw/retire budget: is `vault` a listed curator vault?
interface ICuratorRegistryMin {
    function isListed(address vault) external view returns (bool);
    function vaultFactory() external view returns (address);
    function redemptionExposed(address vault) external view returns (bool);
    function owedPhi(address vault) external view returns (uint256);
    function redemptionEngine() external view returns (address);
    function curatorBondEscrow(address vault) external view returns (address);
    function trackedAum(address vault) external view returns (uint256);
    function syncRedemptionExposure(address vault, uint256 next) external;
}

/// @notice Minimal live provenance read for the Registry's canonical primary
///         CuratorVault factory.
interface ICuratorVaultFactoryMin {
    function isFactoryVault(address vault) external view returns (bool);
}

/// @title  ISacrificeLedger (docs/SACRIFICE-TITHE-LEDGER.md)
/// @notice The keeper-free fee-sacrifice tithe ledger satellite. The one
///         quoted rate everywhere becomes ρ = (T + D)/S once wired; while
///         unwired every hook is skipped and behavior is bit-identical to
///         the pre-ledger Transmuter.
interface ISacrificeLedger {
    function transmuter() external view returns (address);
    function onYield(bytes32 asset, bool junior, uint256 amount, uint256 supply) external;
    function onLoss(bytes32 asset, bool junior, uint256 loss, uint256 stakedBefore) external;
    function onTouch(address user, bytes32 asset, bool junior)
        external
        returns (uint256 ptsFlush, uint256 dReal, uint256 dCurrent);
    function onVtSet(address user, bytes32 asset, bool junior, uint256 vtNow) external;
    function onExit(address user, bytes32 asset, bool junior, uint256 vtExit, uint256 staked, uint256 supply)
        external
        returns (uint256 payment, uint256 ptsFlush, bool wasSacrificer);
    function onDrawShares(address user, bytes32 asset, bool junior, uint256 targetCdt, uint256 staked, uint256 supply)
        external
        returns (bool ok, uint256 vtBurn, uint256 netClaim, uint256 ptsFlush, bool wasSacrificer);
    function onTransfer(address from, address to, bytes32 asset, bool junior, uint256 vtAmount)
        external
        returns (uint256 ptsFlushFrom, uint256 ptsFlushTo);
    function currentD(bytes32 asset, bool junior) external view returns (uint256);
    function claimOf(address user, bytes32 asset, bool junior, uint256 staked, uint256 supply)
        external
        view
        returns (uint256 claim, uint256 dReal);
    function totalShareSeconds(bytes32 asset, bool junior, uint256 start, uint256 end) external view returns (uint256);
    function userShareSeconds(address user, bytes32 asset, bool junior, uint256 start, uint256 end)
        external
        view
        returns (uint256);
    function historyBalances(address user, bytes32 asset, bool junior)
        external
        view
        returns (uint256 userVt, uint256 totalVt);
}

/// @title  ILqSeed (W6 Stage 2a)
/// @notice The single call the Transmuter needs into `LqProfileRegistry`: push
///         a signed AGGREGATE virtual-bid depth `delta` for an (asset, tier)
///         slot. Positive on `toggleLqBid`, negative on `untoggleLqBid`. The
///         registry maintains one protocol-owned VIRTUAL profile per slot (F2:
///         aggregate, no per-user profiles) and clamps every fill to the
///         external pot's `usableCdt × 80%`, so overstatement is impossible.
interface ILqSeed {
    function seedVirtual(bytes32 asset, uint256 tier, int256 delta) external;
}

/// @title  ILqVirtualBid (W6 Stage 3, OWNER-CORRECTED 2026-07-22)
/// @notice The LiquidationQueue surface `toggleLqBid`/`untoggleLqBid` drive. A
///         depositor's election is an ORDINARY PER-USER LQ BID whose `Bid.user`
///         IS the depositor — the queue's own `Bid` machinery, not a parallel
///         one. The only difference from a normal bid is HP-51 virtual escrow:
///         no CDT moves at submit; it stays in the depositor's tranche position
///         and is drawn (with a matching share burn) at fill time.
///
///         HP-50 (owner ruling 2026-07-22): the QUEUE asset is DECOUPLED from
///         the TRANCHE asset, so every call carries both. A depositor's
///         WETH-tranche stake can back a WBTC-queue bid, and the SAME stake can
///         back several such legs at once (shared principal, committed in full
///         to each). The queue owns the per-leg bound and the eager cross-leg
///         depletion; the Transmuter is a thin forwarder plus the escrow.
interface ILqVirtualBid {
    function submitVirtualBid(
        bytes32 asset,
        uint256 premium,
        uint256 amount,
        address depositor,
        bool junior,
        bytes32 trancheAsset
    ) external returns (uint256 bidId);
    function retractVirtualBid(
        bytes32 asset,
        uint256 premium,
        address depositor,
        bool junior,
        uint256 amount,
        bytes32 trancheAsset
    ) external returns (uint256 retracted);
    function virtualBidOf(bytes32 asset, uint256 premium, address depositor, bool junior, bytes32 trancheAsset)
        external
        view
        returns (uint256 bidId, uint256 amount);
}

/// @title  Transmuter
/// @notice Solidity port of `specs/quint/organs/transmuter.qnt` (1526 LOC)
///         AND the surface of Rust `contracts/transmuter/src/contract.rs`
///         (1966 LOC) — including the canonical `execute_transmute` CDT↔paired
///         swap that was missing from the prior port (audit P-1).
///
///         Implements:
///           • Per-asset junior/senior tranche vault (Quint:155-210).
///           • The 1:1 CDT↔paired swap with `usage_fee` (Rust:937-1094).
///           • `addRevenue` rate-rise mechanism (Rust:724-767).
///           • `distributeSwapFees` proportional fee distribution (Rust:771-823).
///           • Switching-intent flow gated on `exitVault` per Quint
///             `tranche_entry_covered` predicate (Quint:291-321).
///           • The Phase-D senior haircut snapshot ledger and FIFO refill
///             from BAD_DEBT_WATERFALL.md §§3-5.
///           • Per-user epoch cursors (`lastClaimedEpoch`, `lastMaterializedEpoch`)
///             to bound gas on the haircut paths (audit T-2 / T-3 / P-17).
///           • Affiliate accounting capped at AFFILIATE_LIMIT per user
///             (Rust:1297-1373; audit P-7).
///           • Volume-window + rate-history ledgers (Rust:1098-1144; audit P-9 / P-10).
///
/// @dev    Reviewer roadmap (read inline NatSpec + STEP markers):
///           1. Storage layout block (below).
///           2. `transmute` (the swap) — STEP 1-7.
///           3. `enterVault` / `exitVault` — STEP 1-N, intent gate at STEP 2 of exit.
///           4. Senior haircut ledger: `absorbFromSenior` / `claimRefill` /
///              `refillSeniorClaim`.
///
///         PORT NOTE: where the Quint spec and Rust source diverge, this
///         contract follows Quint per `SOLIDITY_PORT_GUIDE.md`. The Rust
///         source is the source of truth ONLY for behaviour Quint does not
///         model (e.g., the swap mechanics, fee distribution math). All such
///         Rust-derived ports cite `contract.rs:<line>` inline.
contract Transmuter is
    MembraneAccessControl,
    ReentrancyGuard,
    ITransmuterJuniorAbsorber,
    ITransmuterSeniorAbsorber,
    ITransmuterRefill,
    ITransmuterTrancheView,
    ITransmuterAcquisitionView,
    ITransmuterAssignBadDebt,
    ITransmuterDrawTracker
{
    using SafeERC20 for IERC20;

    // =================================================================
    // Types
    // =================================================================

    /// @notice Per-(asset, junior) tranche state. Mirrors Quint:59-62.
    struct TrancheState {
        uint256 vault_token_supply;
        uint256 total_staked;
    }

    /// @notice Pre-mutation rate snapshot for `_assertRateNonDecreasing`.
    ///         Quint:64-67.
    struct TrancheRateAssurance {
        uint256 pre_vault_token_supply;
        uint256 pre_total_staked;
    }

    /// @notice Switching-intent kinds. Mirrors Quint sum type
    ///         `SwitchingIntentKind`. Payload is opaque `bytes`; each variant
    ///         decodes it at use-time (see `_decodeIntentPayload`).
    enum IntentKind {
        JuniorToSenior, // payload: abi.encode(bytes32 asset, uint256 vt_amount)
        JuniorExit, // payload: abi.encode(bytes32 asset, uint256 vt_amount, address recipient)
        SeniorOnboardingExit, // payload: abi.encode(bytes32 asset, uint256 vt_amount, address recipient)
        RemoveAsset, // payload: abi.encode(bytes32 asset, address recipient)
        // R40 fix (owner ruling 2026-10-13): every tranche or slot move, in
        // either direction, is an intent that waits `switching_period`.
        // payload: abi.encode(bytes32 fromAsset, bool fromJunior,
        //                     bytes32 toAsset, bool toJunior, uint256 vt)
        TrancheMove
    }

    /// @notice Stored switching intent. Quint:134-141.
    struct SwitchingIntent {
        uint256 id;
        address user;
        IntentKind kind;
        bytes data;
        uint64 created_at;
        uint64 unlock_time;
        uint64 expire_time;
    }

    /// @notice Operational config. Quint:72-106.
    /// @dev    Cat-A fields (cross-organ contract addresses + token denoms)
    ///         are gated through `_applyConfigChange` (14d+2d timelock).
    struct TConfig {
        address discounts_contract;
        address cdp_contract;
        address collateral_contract;
        address acquisition_contract;
        address revenue_distributor;
        bytes32 cdt_denom;
        bytes32 paired_asset_denom;
        uint256 usage_fee;
        uint256 affiliate_fee;
        bool send_swap_fee;
        uint256 revenue_distributor_fee_percentage;
        // Inert since §6 (RULED 2026-08-23): the manager fee it capped is
        // DELETED. Retained as a config field (constructed across tests/deploy
        // + validated by `_validateConfig`) — never read by any live flow.
        uint256 max_management_fee;
        uint64 switching_period;
        uint64 switching_execution_window;
    }

    /// @notice Affiliate data record. Mirrors Rust `AffiliateData`.
    /// @dev    Capped at `AFFILIATE_LIMIT` entries per user (Rust state.rs:45).
    struct AffiliateRecord {
        address affiliate_address;
        uint256 affiliate_fee; // fixed at registration time (DECIMAL_FRACTIONAL)
        uint64 time_affiliated;
    }

    /// @notice Daily conversion-rate history entry. Rust state.rs:48.
    struct RateHistoryEntry {
        uint64 timestamp;
        uint256 conversion_rate; // scaled by 1e12 per Rust:1131
    }

    /// @notice Rolling per-epoch volume snapshot. Rust state.rs:32-35.
    /// @dev    `cumulativeVolume` is the all-time tape; the per-call deltas
    ///         live in the rolling `currentWindow`.
    struct VolumeWindow {
        uint256 cdt_swapped;
        uint256 cdt_received;
        uint256 paired_asset_swapped;
        uint256 paired_asset_received;
        uint64 block_time;
        uint256 cumulative_volume;
    }

    /// @notice TransmuteSnapshot mirrors Rust TransmuteSnapshot
    ///         (state.rs:53-59). Capped vec; oldest dropped on overflow.
    struct TransmuteSnapshot {
        bytes32 offered_asset;
        uint256 offered_amount;
        bytes32 received_asset;
        uint256 received_amount;
        uint64 block_time;
    }

    // =================================================================
    // Hard caps (port-immutable, not config)
    // =================================================================

    /// @notice Per-user affiliate cap. Mirrors Rust `AFFILIATE_LIMIT = 10`.
    uint256 internal constant AFFILIATE_LIMIT = 10;

    /// @notice Tranche key of the GLOBAL SENIOR position (= `bytes32(max)`,
    ///         `MembraneConstants.GLOBAL_SENIOR_KEY`). Created only by an
    ///         untranched `enterVault` (empty arrays); exited with
    ///         `exitVault([GLOBAL_SENIOR], [false], …)`; refills claimed with
    ///         `claimRefill(GLOBAL_SENIOR)`. Collateral refuses to register
    ///         it, so every asset-validated entrypoint rejects it.
    bytes32 internal constant GLOBAL_SENIOR = MembraneConstants.GLOBAL_SENIOR_KEY;

    /// @notice Half-life of the global senior tranche's per-asset exposure
    ///         weight (code constant, not a param). Weights halve on a global
    ///         30-day grid, so every asset decays in lockstep and the RATIOS
    ///         only move when new revenue lands.
    uint256 internal constant GS_WEIGHT_HALF_LIFE = 30 days;

    /// @notice TransmuteHistory / VolumeHistory caps. Mirrors Rust default.
    uint256 internal constant TRANSMUTE_HISTORY_CAP = 200;
    uint256 internal constant VOLUME_HISTORY_CAP = 365;
    uint256 internal constant RATE_HISTORY_CAP = 365;

    /// @notice 1 day minimum between rate-history snapshots (Rust:1113).
    uint256 internal constant RATE_HISTORY_MIN_INTERVAL_S = 1 days;

    /// @notice Max epochs walked per `claimRefill` / `_materializeSeniorSnapshots`
    ///         call. Caps gas at ~50 SLOADs * 21k = ~1.05M gas (well inside
    ///         block limits). If a user has more pending epochs they call again.
    /// @dev    Audit T-2 / T-3 remediation. Combined with `lastClaimedEpoch`
    ///         and `lastMaterializedEpoch` cursors so callers walk only NEW
    ///         epochs since their last interaction.
    uint256 internal constant MAX_EPOCHS_PER_CALL = 64;

    // =================================================================
    // Storage — base spec
    // =================================================================

    TConfig public config;

    /// @notice REMEDIATION (Stream 1 / Phase O): LtvDisco wiring slot used
    ///         by `enterVault` to trigger autonomous onboarding on the first
    ///         capital-at-risk deposit for an unknown asset. Default
    ///         `address(0)` ⇒ feature disabled (back-compat with existing
    ///         test fixtures that don't wire Disco). Owner sets via
    ///         `setLtvDiscoStream1`.
    address public ltvDiscoStream1;

    /// @notice Per-(user, asset, junior) vault-token (share) balance.
    /// @dev    Quint:157 USER_TRANCHES.
    mapping(address => mapping(bytes32 => mapping(bool => uint256))) public userTranches;

    /// @notice Per-(user, asset, junior) cost basis, in the SAME value units
    ///         as `TrancheState.total_staked` (CDT-equivalent). Written at
    ///         every path that credits a user's tranche stake and prorated
    ///         out at every exit path. Realized share-price appreciation
    ///         (`stake - basisOut`) is awarded as Lender-class POINTS only —
    ///         nothing is carved from principal (see Transmuter §appreciation
    ///         points; `_realizeAppreciation`).
    mapping(address => mapping(bytes32 => mapping(bool => uint256))) public costBasis;

    /// @notice Per-(asset, junior) tranche state. Quint:159 TRANCHE_STATES.
    mapping(bytes32 => mapping(bool => TrancheState)) public trancheStates;

    /// @notice Per-(asset, junior) pre-mutation snapshot for rate assurance.
    ///         Quint:161 TRANCHE_RATE_ASSURANCE.
    mapping(bytes32 => mapping(bool => TrancheRateAssurance)) public trancheRateAssurance;

    /// @notice Sum of `total_staked` across every tranche. Rust state.rs:22.
    uint256 public totalTrancheStaked;

    /// @notice Acquisition-routed deposit total. Read by Acquisition's
    ///         `_assertAcquisitionRateAssurance`.
    uint256 public acquisitionDepositTotalValue;

    /// @notice Per-user deposited-principal base, kept in sync with active
    ///         stake on entry/exit/draw (audit T-13).
    mapping(address => uint256) public userPrincipalBase;

    /// @notice Switching intents and per-user index.
    mapping(uint256 => SwitchingIntent) public switchingIntents;
    uint256 public nextIntentId = 1;
    mapping(address => mapping(uint256 => bool)) public userIntentIndex;

    /// @notice Executed-intent ledger: tracks "ready to consume" intent budget
    ///         per (user, kind, asset, junior). `executeSwitch` increments the
    ///         budget by the intent's `vt_amount`; `exitVault` (and friends)
    ///         debits by the consumed amount. Required to enforce the
    ///         tranche_entry_covered Quint predicate per audit T-4 / P-2.
    /// @dev    Key layout: user -> intentKind -> asset -> junior -> budget.
    ///         For `SeniorOnboardingExit` and `RemoveAsset` we encode junior=false.
    ///         For `JuniorToSenior` we encode junior=true (source side).
    mapping(address => mapping(uint8 => mapping(bytes32 => mapping(bool => uint256)))) public intentBudget;

    /// @notice R25 — the ONE exit right a holder can have for a seat
    ///         `(user, asset, junior)`. A junior seat is the `JuniorExit`
    ///         kind, a senior seat the `SeniorOnboardingExit` kind.
    /// @dev    Owner, 2026-11-15: "Every unstake/exit intent expires after 2
    ///         days. The Transmuter exit budget with no expiry is a defect."
    ///         Before this, `executeSwitch` ADDED the requested amount to
    ///         `intentBudget`, which never expired and was never checked
    ///         against a balance, so one request for any amount gave a
    ///         standing instant exit for any shares that later reached the
    ///         holder.
    ///         Three rules now hold together (board Q86 part H):
    ///         1. ONE LIVE RIGHT per seat. A request reverts while an earlier
    ///            request is pending or an executed budget is unexpired.
    ///         2. IT EXPIRES. The executed budget is spendable only until the
    ///            request's own `expire_time`
    ///            (`unlock_time + switching_execution_window`, 2 days at
    ///            deploy).
    ///         3. IT IS TIED TO THE SHARES. The right starts at the amount
    ///            requested, which must not exceed the holder's balance, and
    ///            is lowered to the balance whenever the balance falls. Shares
    ///            that arrive later never raise it. So it covers only shares
    ///            held without a break since the request.
    struct ExitRight {
        /// Pending request: the shares it may still cover. Zero once executed.
        uint128 cap;
        /// Executed budget: the last second it may be spent. Zero if none.
        uint64 expireTime;
        /// Pending request id in `switchingIntents`. Zero once executed.
        uint64 intentId;
    }

    mapping(address => mapping(bytes32 => mapping(bool => ExitRight))) public exitRights;

    // =================================================================
    // Senior haircut ledger — BAD_DEBT_WATERFALL.md §5
    // =================================================================

    /// @notice Per-asset monotonic haircut counter. Bumps on each non-zero
    ///         residual recorded by `absorbFromSenior`. BAD_DEBT_WATERFALL §5.1.
    mapping(bytes32 => uint256) public epochId;

    /// @notice Per-asset total senior shares as of the given epoch's haircut.
    ///         `snapshotShares[epoch][asset]`. Recorded at epoch-bump time.
    mapping(uint256 => mapping(bytes32 => uint256)) public snapshotShares;

    /// @notice Per-(epoch, asset, user) senior share at snapshot. Lazily
    ///         filled on first interaction inside the epoch.
    mapping(uint256 => mapping(bytes32 => mapping(address => uint256))) public shareAtSnapshot;

    /// @notice `shareAtSnapshot` finalization flag.
    mapping(uint256 => mapping(bytes32 => mapping(address => bool))) public snapshotted;

    /// @notice Per-asset stack of outstanding claims, oldest-first. FIFO
    ///         drained by `refillSeniorClaim`.
    mapping(uint256 => mapping(bytes32 => uint256)) public outstandingClaim;

    /// @notice Oldest-non-zero epoch index for `asset`.
    mapping(bytes32 => uint256) public oldestOpenEpoch;

    // -----------------------------------------------------------------
    // Global open-claim registry — BAD_DEBT_WATERFALL.md global recap
    // -----------------------------------------------------------------
    // PORT DIVERGENCE: holes are recapitalized GLOBALLY, largest-first, across
    // all assets (`refillLargestFirst`). This registry enumerates every open
    // haircut claim so the RevenueDistributor can (a) cheaply ask "is any hole
    // open?" via `totalOutstandingHole` and (b) fill the largest one first.

    /// @notice Sum of every open `outstandingClaim` across all assets/epochs.
    ///         O(1) "is the protocol underwater?" signal for the distributor.
    uint256 public totalOutstandingHole;

    /// @notice Global senior exposure weight: decaying sum of the senior
    ///         revenue the RevenueDistributor credited per collateral asset
    ///         (design memo §3). Only RevDist-sourced revenue counts — it is
    ///         interest borrowers actually paid, so a junk listing or a
    ///         self-dealt `addRevenue` donation cannot manufacture exposure.
    ///         `(w, period)`: value as of `period = t / GS_WEIGHT_HALF_LIFE`.
    struct GsWeight {
        uint192 w;
        uint64 period;
    }

    mapping(bytes32 => GsWeight) internal _gsWeight;
    GsWeight internal _gsWeightTotal;

    /// @notice Per-(epoch, asset) refill actually paid out, all users. Clamps
    ///         `claimRefill` so one epoch can never pay more than it consumed
    ///         — defence-in-depth for the lazy-snapshot class (a snapshot
    ///         taken after a share top-up would otherwise over-claim and
    ///         drain OTHER epochs' escrow).
    mapping(uint256 => mapping(bytes32 => uint256)) internal _epochPaidTotal;

    /// @notice One open haircut claim, identified by (asset, epoch).
    struct OpenClaim {
        bytes32 asset;
        uint256 epoch;
    }

    /// @notice Enumerable set of open claims (swap-pop on fill).
    OpenClaim[] private _openClaims;

    /// @notice `(asset,epoch) → index+1` into `_openClaims` (0 ⇒ not present).
    mapping(bytes32 => mapping(uint256 => uint256)) private _openClaimIndexPlus1;

    /// @notice Per-call bound on the largest-first scan/fill loop so a large
    ///         open-claim set can't gas-DoS a distribution. Remaining claims
    ///         heal on subsequent `distribute()`s (still monotonic).
    uint256 internal constant MAX_RECAP_CLAIMS_PER_CALL = 64;

    /// @notice R40 (I2): a tranche whose share price (T + D)/S is below
    ///         1/MIN_MINT_PRICE_INV (1e-9 CDT per share) counts as wiped and
    ///         refuses mints. See `_creditTranche`.
    uint256 internal constant MIN_MINT_PRICE_INV = 1e9;

    /// @notice Per-user accumulator of refilled CDT per asset.
    mapping(address => mapping(bytes32 => uint256)) public claimRefilled;

    /// @notice Per-(asset, user) snapshot of which epoch the user joined the
    ///         senior tranche at. BAD_DEBT_WATERFALL §5.3 new-entrant exclusion.
    mapping(bytes32 => mapping(address => uint256)) public seniorJoinedAtEpoch;

    /// @notice CDT held in escrow by this contract for haircut payouts.
    uint256 public seniorRefillEscrow;

    /// @notice Per-(user, asset) cursor: highest epoch the user has already
    ///         claimed. `claimRefill` starts walking at `lastClaimedEpoch+1`.
    /// @dev    Audit T-2 fix; bounds gas at MAX_EPOCHS_PER_CALL per call.
    mapping(address => mapping(bytes32 => uint256)) public lastClaimedEpoch;

    /// @notice Per-(user, asset) cursor: highest epoch the user has already
    ///         materialized via `_materializeSeniorSnapshots`. Audit T-3 fix.
    mapping(address => mapping(bytes32 => uint256)) public lastMaterializedEpoch;

    /// @notice CDT token (the asset that funds refill payouts AND one half
    ///         of the swap pair). The Tokenfactory cast in `lib/Tokenfactory.sol`
    ///         provides `pull` / `send` per SOLIDITY_PORT_GUIDE Translation
    ///         Rule 1.
    IERC20 public immutable cdt;

    /// @notice Paired-asset ERC20 (the non-CDT half of the swap pair).
    /// @dev    Set at construction. `paired_asset_denom` (bytes32) in
    ///         `config` is the legacy identifier; `pairedAsset` is the
    ///         contract address used by the inline ERC20 transfers per
    ///         Translation Rule 1.
    IERC20 public immutable pairedAsset;
    /// @notice Native decimals of the configured paired token. Internal value
    ///         and curator exposure remain canonical 18-decimal CDT units.
    uint8 public immutable pairedAssetDecimals;
    /// @notice Absolute decimal conversion factor. Direction is determined by
    ///         `pairedAssetDecimals` through DecimalNormalizer.
    uint256 public immutable pairedScale;

    // Q89 merge note (2026-11-15): `master` declared its own `pairedScale`
    // here (`10**(18 - dec(paired))`, paired decimals <= 18 only; G1 of
    // docs/GLOBAL-SENIOR-TRANCHE-DESIGN.md §6, option O2 of
    // docs/PAIRED-ASSET-DECIMALS-DESIGN.md). Both lines fixed the same
    // defect. The curator line's DecimalNormalizer form above is kept
    // because it is the wider one (0..77 decimals, explicit rounding); for
    // <= 18 decimals the two give the same numbers. The unit rule is the
    // same on both lines: EVERY tranche ledger is in canonical 18-decimal
    // CDT units, each CDT<->paired crossing converts, and paired-only
    // accumulators (`cumulativePaired*`, `deployedPairedAsset`,
    // `unallocatedPairedRevenue`) stay in native paired units. No silent
    // 18-decimal fallback: a token without `decimals()` reverts construction.

    // -----------------------------------------------------------------
    // Swap + revenue accounting (Rust:937-1094, :724-767, :771-823)
    // -----------------------------------------------------------------

    /// @notice Mirror of the original residual stored at epoch open.
    ///         Used so `claimRefill` can compute `consumedSoFar` in O(1).
    mapping(uint256 => mapping(bytes32 => uint256)) private _initialResidualAt;

    /// @notice Per-(user, asset, epoch) cumulative paid bookkeeping.
    mapping(address => mapping(bytes32 => mapping(uint256 => uint256))) private _epochClaimPaid;

    /// @notice CDT-equivalent fee accumulator when `send_swap_fee == false`.
    ///         Drained proportionally to all tranches by `distributeSwapFees`.
    /// @dev    Rust state.rs:25 UNDISTRIBUTED_FEES.
    uint256 public undistributedFees;

    /// @notice Allowlisted callers exempt from `usage_fee` on transmute.
    ///         The CDP contract is implicitly allowlisted in Rust:1683.
    mapping(address => bool) public swapAllowlist;

    /// @notice Allowlisted deployment venues — drives `DEPLOYED_PAIRED_ASSET`
    ///         tracking. Rust:1689-1699 queries CDP for venue membership; we
    ///         keep a local set settable by governance. Empty set ⇒ no
    ///         deployment-venue accounting (the default).
    mapping(address => bool) public deploymentVenue;

    /// @notice Paired-asset units currently outstanding from allowlisted
    ///         deployment venues. Rust state.rs:38.
    uint256 public deployedPairedAsset;

    /// @notice Paired-asset fees not yet converted to CDT (carry across calls).
    ///         Rust state.rs:41.
    uint256 public pendingPairedRevenue;

    /// @notice Paired-asset lender revenue received through RevenueDistributor
    ///         and reserved until a later, explicitly configured tranche
    ///         allocation consumes it. Kept separate from swap-fee inventory.
    uint256 public unallocatedPairedRevenue;

    /// @notice All-time cumulative swap volume (CDT-equivalent units). Rust
    ///         state.rs:32.
    uint256 public cumulativeVolume;

    /// @notice Current open volume window. Rust state.rs:35.
    VolumeWindow public volumeWindow;

    /// @notice Last time `addToRateHistory` was called (Rust state.rs:49).
    uint64 public lastRateUpdate;

    /// @notice Capped histories — newest at end; oldest pruned on overflow.
    TransmuteSnapshot[] public transmuteHistory;
    VolumeWindow[] public volumeHistory;
    RateHistoryEntry[] public rateHistory;

    // =================================================================
    // CapController wiring (Work 2c)
    // =================================================================

    /// @notice Optional CapController address. When non-zero, `enterVault`
    ///         enforces the CDT-side LP cap and `transmute` calls
    ///         `updateOnSwap` after every swap.
    ICapController public capController;

    // =================================================================
    // LP denomination tracking (Work 2a)
    // =================================================================

    /// @notice CDT deposited as LP (net: deposits − withdrawals).
    ///         Updated in `enterVault` and `exitVault`. Includes only
    ///         user LP deposits; does NOT include acquisition-path deposits
    ///         because the acquisition contract manages its own accounting.
    uint256 public cdtSideTotal;

    /// @notice Paired-asset deposited as LP (net: deposits − withdrawals),
    ///         normalized to canonical 18-decimal value units.
    uint256 public pairedSideTotal;
    /// @notice CDT that lenders deposited less CDT that lenders took out. This
    ///         is the most USDC that lenders can have pulled by depositing CDT
    ///         and leaving in USDC (owner, 2026-12-24, board Q295).
    /// @dev Unlike `cdtSideTotal`, an exit paid in USDC does not lower it. A
    ///      deposit-and-exit loop therefore cannot reopen the deposit limit.
    uint256 public lenderCdtNet;

    // =================================================================
    // Composition targeting (P-19 port — Rust `cdt_target_ratio` +
    // `ensure_deposit_alignment`, contract.rs:1733-1793)
    // =================================================================

    /// @notice Target CDT share of the pool's on-hand CDT+paired holdings
    ///         (DECIMAL_FRACTIONAL-scaled). DESIGN INTENT (user-confirmed
    ///         2026-07-02): all Transmuter assets are tranched and tranche
    ///         deposits ARE the swap inventory — composition is steered by
    ///         gating what may ENTER via `enterVault`, never by reserving
    ///         stake from swaps. See `_ensureDepositAlignment`.
    uint256 public cdtTargetRatio;

    /// @notice Allowed deviation of the pool's CDT ratio from
    ///         `cdtTargetRatio` (DECIMAL_FRACTIONAL-scaled).
    /// @dev    PORT NOTE: Rust runs the alignment gate unconditionally;
    ///         the port gates on `compositionLeeway > 0` (0 ⇒ disabled)
    ///         for back-compat with pre-prod fixtures that deposit
    ///         arbitrary mixes. Enable by setting both fields via
    ///         `setCompositionTarget`.
    uint256 public compositionLeeway;

    // =================================================================
    // Anti-depeg inflow tracker (Work 2b)
    // =================================================================

    /// @notice All-time monotonically-increasing paired-asset deposited as LP.
    uint256 public cumulativePairedDeposited;

    /// @notice All-time monotonically-increasing USDC swapped in (paired went out).
    ///         Enforced: cumulativePairedSwappedIn ≤ cumulativePairedDeposited
    ///         before each USDC→CDT transmute.
    uint256 public cumulativePairedSwappedIn;

    // =================================================================
    // Per-vault draw/retire budget (W4 — ITransmuterDrawTracker, HP-23)
    // =================================================================

    /// @notice Curator registry (`isListed`). SET-ONCE via `setCuratorRegistry`
    ///         (owner-gated). While zero, `drawForVault` / `retireForVault`
    ///         revert `NotWired` — never no-op (house sink convention).
    address public curatorRegistry;

    /// @notice Redemption engine bound when the curator registry is wired.
    ///         Zero is valid for draw-only registry deployments.
    address public redemptionEngine;

    /// @notice PointsSystem sink. SET-ONCE via `setPointsSystem` (owner-gated).
    ///         While zero, appreciation-point awards at exit are skipped
    ///         (exits behave exactly as before wiring); once set, exits report
    ///         realized appreciation as Lender-class points (best-effort — a
    ///         points revert never bricks an exit). POINTS ONLY, no transfers.
    address public points;

    /// @notice R16 LiquidityStressController. SET-ONCE via
    ///         `setStressController` (owner-gated). Every paired-liquidity
    ///         entrypoint checkpoints it BEFORE (closes the elapsed interval
    ///         under the old utilization) and AFTER (observes the new
    ///         utilization / redemption shortfall, so the gate opens in the
    ///         same tx whichever condition arrives second). Best-effort: a
    ///         reverting controller never bricks a lender or vault flow.
    address public stressController;

    /// @notice SacrificeLedger satellite (docs/SACRIFICE-TITHE-LEDGER.md).
    ///         SET-ONCE via `setSacrificeLedger` (owner-gated). While zero,
    ///         every ledger hook is skipped and all tranche math is
    ///         bit-identical to the pre-ledger Transmuter; once wired, the
    ///         quoted rate everywhere becomes rho = (T + D)/S (D = the
    ///         outstanding sacrifice tithe) -- keeper-free boost, no burns.
    address public sacrificeLedger;

    /// @notice Per-vault cumulative GROSS CDT→USDC drawn (monotone; profits
    ///         never decrease it). HP-23. Auto-getter satisfies
    ///         `ITransmuterDrawTracker.drawnOf`.
    mapping(address => uint256) public override drawnOf;

    /// @notice Per-vault cumulative USDC→CDT retired (monotone). Capped by
    ///         `drawnOf` — external-USDC deposits create NO budget (HP-23).
    ///         Auto-getter satisfies `ITransmuterDrawTracker.retiredOf`.
    mapping(address => uint256) public override retiredOf;

    /// @notice Per-vault cumulative paired asset delivered to authenticated
    ///         Transmuter share exits. Distinct from `retiredOf`: retirement
    ///         returns paired assets to the Transmuter, while redemption sends
    ///         them directly to the lender and places matching CDT in the
    ///         curator vault's liquidation-recall buffer.
    mapping(address => uint256) public redeemedOf;

    // =================================================================
    // W6 Stage 2 — transmuter-as-liquidator (LQ virtual bids + draw path)
    // =================================================================

    /// @notice SET-ONCE wiring to the `LqProfileRegistry` (`seedVirtual`).
    ///         While zero, `toggleLqBid`/`untoggleLqBid` revert `NotWired`.
    ///         Owner-set (house sink convention — re-pointing reverts).
    address public lqRegistry;

    /// @notice SET-ONCE wiring to the liquidation consumer — the `LiqQueue`.
    ///         It is BOTH the only caller of `drawForLiquidation` AND the ledger
    ///         `toggleLqBid`/`untoggleLqBid` write the depositor's per-tier bids
    ///         into. While zero, all three revert `NotWired`.
    address public liquidationConsumer;

    /// @notice HP-50 (owner ruling 2026-07-22) — DELETED. The per-(user, asset,
    ///         junior) "sum across tiers" bound is WRONG under shared-principal
    ///         bidding: one principal is committed IN FULL to every leg it
    ///         elects, not split across them, so the bound is PER LEG. It now
    ///         lives in `LiqQueue.submitVirtualBid`, checked against
    ///         `userStakeCdt(depositor, trancheAsset, junior)` — the same seam
    ///         that owns the eager cross-leg depletion. Read a live election
    ///         with `lqElected` / `LiqQueue.virtualBidOf`.

    // -----------------------------------------------------------------
    // Affiliates (Rust:1297-1373)
    // -----------------------------------------------------------------

    /// @notice user -> affiliate registry. Capped at AFFILIATE_LIMIT.
    mapping(address => AffiliateRecord[]) public affiliates;

    /// @notice Permanent evidence that tranche ownership has existed. Appended
    ///         after the pre-existing storage layout: live stake may return to
    ///         zero after a full loss or full exit, but a fresh ledger still
    ///         cannot reconstruct the elapsed ownership.
    bool public trancheHistoryStarted;

    /// REMOVED (SEV-3): `affiliatePaidCumulative` — a `user -> affiliate ->
    /// "cumulative paid"` counter that `enterVault` STEP 8 incremented while
    /// transferring nothing, and which had ZERO readers repo-wide. Affiliate
    /// deposits accrue no payable balance on this contract (see the STEP 8
    /// note in `enterVault`), so a "paid" ledger is unbacked. The affiliate
    /// REGISTRY above is the real, Rust-faithful state.

    // =================================================================
    // Withdrawal Denomination Choice
    // =================================================================

    enum WithdrawAs {
        PROPORTIONAL, // split by actual contract balance ratio (default)
        CDT, // prefer CDT; fallback to paired if insufficient
        PAIRED // prefer paired; fallback to CDT if insufficient
    }

    // =================================================================
    // Errors
    // =================================================================

    error NotCdp();
    error NotRevenueDistributor();
    error NotAcquisition();
    error NotIntentOwner();
    error ZeroAmount();
    error UsageFeeAboveCap();
    error RevDistPctAboveCap();
    error MaxMgtFeeAboveCap();
    error SwitchingPeriodBelowFloor();
    error WindowMalformed();
    error UnknownConfigField(bytes32 fieldId);
    error AssetInOnboarding(bytes32 asset);
    error IntentNotReady();
    error IntentExpired();
    error IntentNotFound();
    error UnknownIntentKind();
    error InsufficientShares(uint256 requested, uint256 have);
    /// @notice R40: S > 0 with (T + D)·1e9 < S. The shares have no price (or
    ///         a dust one), so a mint would hand the new stake to them. See
    ///         `_creditTranche` for when the tranche reopens.
    error TrancheWiped(bytes32 asset, bool junior);
    /// @notice R40: a non-zero deposit or move would mint zero shares.
    error ZeroSharesMinted();
    error RateAssuranceFailed(bytes32 asset, bool junior);
    error InvalidSwapFunds();
    error InvalidDecimals(address asset, uint8 decimals);
    error PairedTransferMismatch(uint256 expected, uint256 received);
    error PairedRevenueUnderbacked(uint256 reserve, uint256 balance);
    error InsufficientPairedBalance();
    error ExitPayoutShortfall(uint256 stake, uint256 available);
    error ExitPayoutNotRepresentable(uint256 stake, uint256 cdtAvailable, uint256 pairedScale);
    error RepayExceedsFreeCdt(uint256 requested, uint256 free);
    error CdtToPairedRestricted();
    error UsageFeeBlocks();
    error UsageFeeZero();
    error AffiliateLimit();
    error AffiliateFeeAboveCap();
    error RateHistoryTooSoon(uint256 secondsSince);
    error IntentNotCovered(bytes32 asset, bool junior, uint256 vtAmount);
    /// @notice R25 — a request while the seat already has a pending request
    ///         or an unexpired executed budget. Cancel, spend or wait first.
    error ExitRightAlreadyLive(bytes32 asset, bool junior);
    error AffiliateFeeAboveAffCap();
    error TrancheUpdateUnsupported();
    /// @notice REMEDIATION (P-20): rejected because the supplied asset is not
    ///         a registered collateral on the wired Collateral contract.
    error InvalidCollateralAsset(bytes32 asset);
    /// @notice REMEDIATION (P-3): `repayUserDebt` requires a non-zero CDT
    ///         amount AND must not exceed the user's CDT-equivalent stake.
    error RepayExceedsUserStake(uint256 requested, uint256 available);
    /// @notice REMEDIATION (P-6): `transferDepositOwnership` requires the
    ///         caller to be the `fromUser` (matches Rust `info.sender ==
    ///         user`) and a non-zero amount.
    error NotDepositOwner();

    /// @notice Work 2a: cap check failed — CDT-side LP would exceed cap.
    error CapExceeded(uint256 cdtAfter, uint256 pairedAfter, uint256 cap);

    /// @notice Work 2b: USDC-in swap would drain more USDC than was deposited.
    error ExceedsUsdcLpFloor(uint256 requested, uint256 available);
    error NotWired();
    error RegistryAlreadyWired();
    error ExistingTrancheStake(uint256 totalStaked);
    error TrancheHistoryAlreadyStarted();
    error InvalidSacrificeLedger(address ledger);
    error SacrificeLedgerBindingMismatch(address ledger, address expected, address actual);
    error InvalidRedemptionEngine(address engine);
    error RedemptionEngineAssetMismatch(address expected, address actual);
    error RedemptionEngineDecimalsMismatch(uint8 expected, uint8 actual);
    error RedemptionEngineScaleMismatch(uint256 expected, uint256 actual);
    error RedemptionEngineTransmuterMismatch(address expected, address actual);
    error NotListedVault(address vault);
    error NotPrimaryCuratorVault(address vault);
    error VaultNotRedemptionCapable(address vault);
    error OutstandingPhi(address vault, uint256 owed);
    error MissingCuratorBondEscrow(address vault);
    error InvalidCuratorBondEscrow(address vault, address escrow);
    error RetireExceedsBudget(uint256 retiredAfter, uint256 drawn);
    error InvariantViolation_RetireGtDraw(address vault);
    error NotRedemptionEngine();
    error RedemptionExceedsExposure(uint256 closeAfter, uint256 drawn);
    error RedemptionBurnExceedsRequested(uint256 burned, uint256 requested);
    error RedemptionAccountingMismatch(uint256 routed, uint256 served, uint256 unused);
    error RedemptionSlippageExceeded(uint256 served, uint256 minOut);
    /// @notice W6 Stage 2a: retraction exceeds the caller's elected amount.
    error LqBidUnderflow(uint256 requested, uint256 elected);
    /// @notice W6: a SET-ONCE wire (`lqRegistry`/`liquidationConsumer`) was
    ///         already bound; re-pointing is refused.
    error AlreadyWired();
    /// @notice W6 Stage 2b: caller is not the wired liquidation consumer.
    error NotLiquidationConsumer();
    error DepositMisaligned(uint256 newRatio, uint256 target, uint256 leeway);
    error RatioAboveOne();

    // =================================================================
    // Events
    // =================================================================

    event ConfigUpdated();
    event EnteredVault(
        address indexed sender, address indexed recipient, uint256 fundsCdt, uint256 fundsPaired, bytes32 affiliate
    );
    event ExitedVault(address indexed sender, address indexed effectiveUser, address indexed recipient, uint256 amount);
    event Transmuted(
        address indexed sender,
        address indexed recipient,
        bool cdtIn,
        uint256 offeredAmount,
        uint256 receivedAmount,
        uint256 fee
    );
    event SwapFeesDistributed(uint256 distributed, uint256 remaining);
    /// @notice R40 review F1/F1b: stake no share owns (yield into a share-less
    ///         tranche, or a last holder's burn residue) moved to the swap-fee pot.
    event OrphanStakePooled(bytes32 indexed asset, bool junior, uint256 amount);
    event SwapFeesRouted(address indexed revenueDistributor, uint256 amount);
    event RevenueAdded(bytes32 indexed asset, bool junior, uint256 amount);
    event PairedRevenueAccepted(address indexed revenueDistributor, uint256 amount, uint256 unallocatedTotal);
    event JuniorAbsorbed(bytes32 indexed asset, uint256 requested, uint256 absorbed);
    event SeniorAbsorbed(bytes32 indexed asset, uint256 requested, uint256 absorbed, uint256 residual);
    event SeniorHaircutOpened(bytes32 indexed asset, uint256 indexed epochId, uint256 residual, uint256 snapshotShares);
    event SeniorClaimRefilled(bytes32 indexed asset, uint256 indexed epochId, uint256 consumed, uint256 remainingClaim);
    event SeniorClaimDrained(address indexed user, bytes32 indexed asset, uint256 amount);
    /// @notice `refillLargestFirst` hit its per-call claim cap with holes still
    ///         open; the remainder heals on the next distribution.
    event RecapClaimCapHit(uint256 openClaimsRemaining, uint256 unfilledAmount);
    /// @notice A tranche move executed: `vt` source shares were burned at the
    ///         source rate for `value` CDT, and `value` was minted into the
    ///         target at the target rate (R40 fix — moves are by value).
    event TrancheMoved(
        address indexed user,
        bytes32 fromAsset,
        bool fromJunior,
        bytes32 toAsset,
        bool toJunior,
        uint256 vt,
        uint256 value
    );
    event SwitchRequested(uint256 indexed id, address indexed user, IntentKind kind, uint64 unlockTime);
    event SwitchExecuted(uint256 indexed id, address indexed user, IntentKind kind);
    event SwitchCancelled(uint256 indexed id, address indexed user);
    /// REMOVED (SEV-3): `AffiliatePaid(address,uint256)` — `enterVault` emitted
    /// it on every affiliated deposit without moving a single token. No
    /// affiliate payout exists on this contract; `AffiliateRegistered` below is
    /// the only truthful affiliate signal.
    event AffiliateRegistered(address indexed user, address indexed affiliate, uint256 fee);
    event AssignedBadDebt(bytes32 indexed asset, uint256 jSlash, uint256 sSlash, uint256 residual);
    event RateHistoryAppended(uint64 timestamp, uint256 conversionRate);
    event VolumeWindowRolled(uint64 timestamp, uint256 cumulativeVolume);
    event SwapAllowlistUpdated(address indexed who, bool allowed);
    event DeploymentVenueUpdated(address indexed venue, bool isVenue);
    /// @notice REMEDIATION (P-3): emitted after a successful CDP repay funded
    ///         by a depositor's tranche stake.
    event UserDebtRepaid(
        uint256 indexed positionId,
        address indexed user,
        bytes32 indexed asset,
        bool junior,
        uint256 vtBurned,
        uint256 cdtRepaid
    );
    /// @notice REMEDIATION (P-6): emitted on `transferDepositOwnership`. The
    ///         receiver inherits the sender's `seniorJoinedAtEpoch` (when the
    ///         transfer is on the senior side), so future haircut snapshots
    ///         still exclude legacy entrants per BAD_DEBT_WATERFALL §5.3.
    event DepositOwnershipTransferred(
        address indexed fromUser, address indexed toUser, bytes32 indexed asset, bool junior, uint256 vtAmount
    );

    event CapControllerSet(address indexed capController);
    event CdtSideTotalsUpdated(uint256 cdtSideTotal, uint256 pairedSideTotal);
    event CompositionTargetUpdated(uint256 cdtTargetRatio, uint256 compositionLeeway);
    event CuratorRegistrySet(address indexed curatorRegistry);
    event PointsSystemSet(address indexed points);
    event StressControllerSet(address indexed controller);
    error StressControllerNotContract();
    event SacrificeLedgerSet(address indexed ledger);
    event VaultDrawn(address indexed vault, uint256 cdtIn, uint256 usdcOut, uint256 drawnCumulative);
    event VaultRetired(address indexed vault, uint256 usdcIn, uint256 cdtOut, uint256 retiredCumulative);
    event VaultRedemptionRecorded(address indexed vault, uint256 amount, uint256 redeemedCumulative);
    event TrancheSharesRedeemed(
        address indexed user,
        address indexed recipient,
        bytes32 indexed asset,
        bool junior,
        uint256 sharesBurned,
        uint256 pairedOut
    );
    // W6 Stage 2
    event LqRegistrySet(address indexed lqRegistry);
    event LiquidationConsumerSet(address indexed consumer);
    /// @notice HP-50: `asset` is the TRANCHE asset the stake comes from;
    ///         `queueAsset` is the (decoupled) liquidation queue the bid sits in.
    event LqBidToggled(
        address indexed user, bytes32 indexed asset, bool junior, uint256 tier, uint256 amount, bytes32 queueAsset
    );
    event LqBidUntoggled(
        address indexed user, bytes32 indexed asset, bool junior, uint256 tier, uint256 amount, bytes32 queueAsset
    );
    /// @notice A depositor's LQ bid was filled: `cdtAmount` came OFF `user`'s own
    ///         tranche position (shares burned at the live rate) and was sent to
    ///         the queue.
    event LiquidationDrawn(address indexed user, bytes32 indexed asset, bool junior, uint256 cdtAmount);

    // =================================================================
    // Modifiers
    // =================================================================

    modifier onlyCdp() {
        if (msg.sender != config.cdp_contract) revert NotCdp();
        _;
    }

    modifier onlyRevenueDistributor() {
        if (msg.sender != config.revenue_distributor) revert NotRevenueDistributor();
        _;
    }

    // =================================================================
    // Constructor
    // =================================================================

    /// @param owner_              Owner (admin role).
    /// @param governance_         Governance multisig (Cat-A actions).
    /// @param initialCfg          Initial config; see `TConfig`.
    /// @param cdt_                The CDT ERC20.
    /// @param paired_             The paired-asset ERC20 (zero ⇒ swap disabled).
    constructor(address owner_, address governance_, TConfig memory initialCfg, IERC20 cdt_, IERC20 paired_) {
        _initAccessControl(owner_, governance_);
        if (address(cdt_) == address(0)) revert ZeroAddress();
        uint8 cdtDecimals = IERC20Metadata(address(cdt_)).decimals();
        if (cdtDecimals != 18) revert InvalidDecimals(address(cdt_), cdtDecimals);
        uint8 pairedDecimals = address(paired_) == address(0) ? 18 : IERC20Metadata(address(paired_)).decimals();
        if (pairedDecimals > 77) revert InvalidDecimals(address(paired_), pairedDecimals);
        _validateConfig(initialCfg);
        config = initialCfg;
        cdt = cdt_;
        pairedAsset = paired_;
        pairedAssetDecimals = pairedDecimals;
        pairedScale = DecimalNormalizer.scale(pairedDecimals);

        // [STEP init: open the first volume window so `transmute` can roll it.]
        volumeWindow = VolumeWindow({
            cdt_swapped: 0,
            cdt_received: 0,
            paired_asset_swapped: 0,
            paired_asset_received: 0,
            block_time: uint64(block.timestamp),
            cumulative_volume: 0
        });
        // [/STEP init]
    }

    // =================================================================
    // Phase D — bad-debt cascade callbacks (CDP-only)
    // =================================================================

    /// @notice Absorb up to `amount` of bad debt by slashing the junior
    ///         tranche's `total_staked`. `vault_token_supply` unchanged.
    /// @dev    CDP-only. Per BAD_DEBT_WATERFALL §3. Slashes intentionally
    ///         degrade the conversion rate; the rate-assurance call after
    ///         the slash is vacuous-by-design (post-state == pre-state at
    ///         the time of snapshot) — see audit T-9 / `_assertRateNonDecreasing`
    ///         doc-comment. The global senior tranche has no junior leg.
    function absorbFromJunior(bytes32 asset, uint256 amount)
        external
        onlyCdp
        nonReentrant
        returns (uint256 absorbed)
    {
        // [STEP 1: clamp the absorbable amount to current junior stake.]
        TrancheState storage j = trancheStates[asset][true];
        absorbed = amount > j.total_staked ? j.total_staked : amount;
        // [/STEP 1]

        // [STEP 2: apply slash; supply unchanged (only rate degrades).]
        _slash(asset, true, j, absorbed);
        // [/STEP 2]

        // [STEP 3: structural rate-witness; intentionally vacuous post-slash.]
        _snapshotRateAssurance(asset, true, j);
        emit JuniorAbsorbed(asset, amount, absorbed);
        _assertRateNonDecreasing(asset, true);
        // [/STEP 3]
    }

    /// @notice Absorb up to `amount` of bad debt from the SENIOR LAYER of
    ///         `asset`: its explicit senior tranche AND the global senior
    ///         tranche's `1/N` exposure to it, pari passu. Residual beyond
    ///         both opens haircut epoch(s) — see `_absorbSeniorLayer`.
    /// @dev    CDP-only. Per BAD_DEBT_WATERFALL §§4-5 and
    ///         docs/GLOBAL-SENIOR-TRANCHE-DESIGN.md §4.1. `absorbed + residual
    ///         == amount` exactly as before; with no global-senior exposure the
    ///         behaviour is bit-identical to the pre-2026-09-27 absorber.
    function absorbFromSenior(bytes32 asset, uint256 amount)
        external
        onlyCdp
        nonReentrant
        returns (uint256 absorbed, uint256 residual)
    {
        (absorbed, residual) = _absorbSeniorLayer(asset, amount);
        emit SeniorAbsorbed(asset, amount, absorbed, residual);
    }

    /// @notice REMEDIATION (Phase O Stream 3.D): per-asset tranche-staked
    ///         view, sum of junior + senior `total_staked`. Consumed by the
    ///         CDP to autonomously derive `_lentIntoTranche(asset)` for the
    ///         onboarding-window borrow cap. Replaces the deleted manual
    ///         `Cdp.setLentIntoTrancheValue(asset, value)` admin hook.
    /// @dev    WHY: the lent-into-tranche figure exists so the borrow cap
    ///         during onboarding can be derived from real capital backing
    ///         the asset's tranche, not from governance fiat. Reading both
    ///         tranches mirrors `BAD_DEBT_WATERFALL.md §2` (the senior
    ///         leg is what backs lender CDT; the junior leg is the
    ///         first-loss buffer also under risk of slash). The GLOBAL senior
    ///         tranche is deliberately EXCLUDED: it is never exposed to an
    ///         onboarding asset (design memo §5), so it must not raise the
    ///         onboarding borrow cap.
    function trancheTotalStaked(bytes32 asset) external view returns (uint256 staked) {
        // [STEP 1] read junior tranche stake (first-loss buffer)
        staked = trancheStates[asset][true].total_staked;
        // [STEP 2] add senior tranche stake (lender-facing backing)
        staked += trancheStates[asset][false].total_staked;
    }

    /// @notice Legacy combined slash: junior then the senior layer, residual
    ///         opens haircut(s). Mirrors Rust:827-894 — CDP-only per Solidity
    ///         port (Rust allowed any caller; that was a Rust-side bug per P-8).
    ///         The senior leg is the SAME `_absorbSeniorLayer` as
    ///         `absorbFromSenior`, so the LiquidationEngine's
    ///         `transmuterAssign` sink and the Cdp cascade can never disagree
    ///         about the global senior tranche's share.
    function assignBadDebt(bytes32 asset, uint256 amount) external onlyCdp nonReentrant {
        TrancheState storage j = trancheStates[asset][true];
        // [STEP 1: junior first-loss; supply unchanged.]
        uint256 jLoss = amount > j.total_staked ? j.total_staked : amount;
        _slash(asset, true, j, jLoss);
        _snapshotRateAssurance(asset, true, j);
        // [/STEP 1]

        // [STEP 2: senior layer (explicit + global), residual → haircut(s).]
        (uint256 sLoss, uint256 finalResidual) = _absorbSeniorLayer(asset, amount - jLoss);
        // [/STEP 2]

        emit AssignedBadDebt(asset, jLoss, sLoss, finalResidual);
        _assertRateNonDecreasing(asset, true);
    }

    // -----------------------------------------------------------------
    // Global senior tranche (owner ruling 2026-09-27, PORT-ONLY N4)
    // docs/GLOBAL-SENIOR-TRANCHE-DESIGN.md
    // -----------------------------------------------------------------

    /// @notice Global senior tranche `G`'s notional exposure to `asset`:
    ///         `G · w_a / W`, where `w_a` is the asset's decaying RevDist
    ///         senior-revenue weight and `W` the same over all assets; 0 while
    ///         `asset` is onboarding (design memo §3, §5). Used by BOTH the
    ///         loss split and the revenue split, so the tranche earns exactly
    ///         where it bears loss. `Σ_a E_a ≤ G`: no leverage.
    /// @dev    MUST NOT revert — `absorbFromSenior` runs inside the Cdp's H5
    ///         try/catch, where a revert turns the whole senior step into a
    ///         haircut (and `handleAuctionShortfall` / the LE's `assignBadDebt`
    ///         call it bare). A failing Collateral read is "no exposure" on
    ///         both sides.
    function _gsExposure(bytes32 asset) internal view returns (uint256 e) {
        uint256 g = trancheStates[GLOBAL_SENIOR][false].total_staked;
        if (g == 0 || asset == GLOBAL_SENIOR) return 0;
        uint256 wTot = _decayed(_gsWeightTotal);
        uint256 w = _decayed(_gsWeight[asset]);
        if (w == 0 || wTot == 0) return 0;
        address c = config.collateral_contract;
        if (c != address(0)) {
            // LOAD-BEARING: the extcodesize check of a high-level call runs in
            // THIS frame and is not caught below (scripts/check-trycatch-codesize.py).
            if (c.code.length == 0) return 0;
            try ICollateral(c).isAssetInOnboarding(asset) returns (bool onboarding) {
                if (onboarding) return 0;
            } catch {
                return 0;
            }
        }
        e = (g * w) / wTot;
        // Per-asset and total decay floor independently; never exceed G.
        if (e > g) e = g;
    }

    /// @notice The global senior tranche's current notional exposure to
    ///         `asset` (CDT units) — the `E` of the senior-layer split.
    function globalSeniorExposure(bytes32 asset) external view returns (uint256) {
        return _gsExposure(asset);
    }

    /// @notice A weight's value at the current half-life period.
    function _decayed(GsWeight memory x) internal view returns (uint256) {
        return uint256(x.w) >> (block.timestamp / GS_WEIGHT_HALF_LIFE - x.period);
    }

    /// @notice Record `amount` of RevDist senior revenue for `asset` in the
    ///         exposure weights (decay to now, then add).
    function _recordGsWeight(bytes32 asset, uint256 amount) internal {
        uint64 p = uint64(block.timestamp / GS_WEIGHT_HALF_LIFE);
        GsWeight storage a = _gsWeight[asset];
        a.w = uint192(_decayed(a) + amount);
        a.period = p;
        _gsWeightTotal.w = uint192(_decayed(_gsWeightTotal) + amount);
        _gsWeightTotal.period = p;
    }

    /// @notice The senior-layer absorber shared by `absorbFromSenior` and
    ///         `assignBadDebt`. Capital at risk `C = s + E` (explicit senior
    ///         stake + global-senior exposure). `amount >= C` drains both;
    ///         otherwise the global tranche takes `floor(amount·E/C)` and the
    ///         explicit tranche the rest.
    /// @dev    Rounding (N10): a global-senior holder wants its share DOWN, an
    ///         explicit senior wants it UP; the floor puts ≤ 1 wei per event
    ///         on the explicit tranche (two-sided bound pinned by
    ///         `test_gs_lossSplitTwoSided`). The residual is split `s : E`
    ///         into two ordinary open claims so each tranche's holders-of-
    ///         record are refilled for the capital they had at risk; both
    ///         heal through the global largest-first recap. `vault_token_supply`
    ///         is untouched on both tranches (T-8).
    function _absorbSeniorLayer(bytes32 asset, uint256 amount)
        internal
        returns (uint256 absorbed, uint256 residual)
    {
        TrancheState storage s = trancheStates[asset][false];
        TrancheState storage g = trancheStates[GLOBAL_SENIOR][false];
        uint256 e = _gsExposure(asset);
        uint256 c = s.total_staked + e;
        uint256 gLoss;
        if (amount >= c) {
            gLoss = e;
            absorbed = c;
            residual = amount - c;
        } else {
            gLoss = (amount * e) / c;
            absorbed = amount;
        }
        _slash(asset, false, s, absorbed - gLoss);
        _slash(GLOBAL_SENIOR, false, g, gLoss);

        // Vacuous rate witnesses; the rate degrades by design here.
        _snapshotRateAssurance(asset, false, s);
        _snapshotRateAssurance(GLOBAL_SENIOR, false, g);

        if (residual > 0) {
            uint256 rGs = c == 0 ? 0 : (residual * e) / c;
            if (residual > rGs) _openHaircutEpoch(asset, residual - rGs, s.vault_token_supply);
            if (rGs > 0) _openHaircutEpoch(GLOBAL_SENIOR, rGs, g.vault_token_supply);
        }

        _assertRateNonDecreasing(asset, false);
        _assertRateNonDecreasing(GLOBAL_SENIOR, false);
    }

    /// @notice Debit `loss` from one tranche's stake (supply unchanged) and
    ///         shrink the LP-composition tallies pro-rata.
    function _slash(bytes32 asset, bool junior, TrancheState storage ts, uint256 loss) internal {
        if (loss == 0) return;
        // Tithe-ledger loss hook (RULED pari passu, spec section 6):
        // pi scales by (T-L)/T so tithe debts shrink with every claim.
        if (sacrificeLedger != address(0)) {
            ISacrificeLedger(sacrificeLedger).onLoss(asset, junior, loss, ts.total_staked);
        }
        ts.total_staked -= loss;
        totalTrancheStaked -= loss;
        _shrinkSideTotals(loss);
    }

    /// @dev CDT left the pool to a lender (exit) or for a lender (liquidation).
    ///      A curator recall is not counted: it pays USDC for the lender's CDT.
    function _lowerLenderCdt(uint256 amount) internal {
        uint256 net = lenderCdtNet;
        lenderCdtNet = net > amount ? net - amount : 0;
    }

    /// @dev The cap and what it applies to: the smaller of lender USDC and the
    ///      CDT supply. Lender USDC alone can be inflated for one transaction
    ///      with a flash loan. CDT supply needs new collateralized debt.
    function _cdtDepositBase(uint256 pairedAfter) internal view returns (uint256 cap, uint256 base) {
        try capController.getCurrentCap() returns (uint256 c) {
            cap = c;
        } catch {}
        uint256 supply = cdt.totalSupply();
        base = pairedAfter < supply ? pairedAfter : supply;
    }

    /// @notice CDT that lenders can still deposit now.
    function cdtDepositRoom() external view returns (uint256) {
        if (address(capController) == address(0)) return type(uint256).max;
        (uint256 cap, uint256 base) = _cdtDepositBase(pairedSideTotal);
        uint256 limit = Math.mulDiv(cap, base, MembraneConstants.DECIMAL_FRACTIONAL);
        return limit > lenderCdtNet ? limit - lenderCdtNet : 0;
    }

    /// @notice Reduce the CDT/paired LP-composition tallies proportionally to
    ///         `amount` of stake that just left `totalTrancheStaked` (callers
    ///         decrement it first, so the pre-debit total is `+ amount`).
    ///         Contract-wide ratio, not deposit-time ratio.
    function _shrinkSideTotals(uint256 amount) internal {
        uint256 prevTotal = totalTrancheStaked + amount;
        if (prevTotal == 0) return;
        uint256 cdtCut = (amount * cdtSideTotal) / prevTotal;
        cdtSideTotal = cdtSideTotal > cdtCut ? cdtSideTotal - cdtCut : 0;
        uint256 pairedCut = amount > cdtCut ? amount - cdtCut : 0;
        pairedSideTotal = pairedSideTotal > pairedCut ? pairedSideTotal - pairedCut : 0;
    }

    /// @notice RevenueDistributor-only refill priority entry. Drains the
    ///         oldest non-zero outstanding claim FIFO.
    /// @dev    BAD_DEBT_WATERFALL §5.2. Audit T-5 fix: CDT is pulled BEFORE
    ///         the FIFO drain (CEI compliant), then escrow is bumped.
    function refillSeniorClaim(bytes32 asset, uint256 seniorPortion)
        external
        onlyRevenueDistributor
        nonReentrant
        returns (uint256 consumed)
    {
        if (seniorPortion == 0) return 0;

        // [STEP 1 (CEI fix): drain the FIFO and compute `consumed`.]
        // We branch this way because we MUST know `consumed` before pulling
        // tokens (we only pull what we actually consumed).
        uint256 remaining = seniorPortion;
        while (remaining > 0) {
            uint256 e = oldestOpenEpoch[asset];
            if (e == 0) break;
            uint256 outstanding = outstandingClaim[e][asset];
            if (outstanding == 0) {
                _advanceOldestEpoch(asset, e);
                continue;
            }
            uint256 take = remaining > outstanding ? outstanding : remaining;
            outstandingClaim[e][asset] = outstanding - take;
            totalOutstandingHole -= take;
            remaining -= take;
            consumed += take;
            emit SeniorClaimRefilled(asset, e, take, outstanding - take);
            if (outstandingClaim[e][asset] == 0) {
                _removeOpenClaim(asset, e);
                _advanceOldestEpoch(asset, e);
            }
        }
        // [/STEP 1]

        // [STEP 2 (CEI fix): pull CDT only AFTER state is settled.]
        // We pull AFTER state mutation because (a) the only state changed
        // above is FIFO bookkeeping that's identical regardless of token
        // movement, and (b) nonReentrant guards us from a CDT-hook reentry
        // during the pull. Audit T-5.
        if (consumed > 0) {
            cdt.safeTransferFrom(msg.sender, address(this), consumed);
            seniorRefillEscrow += consumed;
        }
        // [/STEP 2]
    }

    /// @notice GLOBAL largest-first recap: fill the biggest open haircut claim
    ///         across ALL assets first, then the next biggest, until `amount`
    ///         is exhausted or no claim remains. PORT DIVERGENCE — the
    ///         RevenueDistributor routes 100% of every asset's revenue here
    ///         while `totalOutstandingHole > 0`, so one asset's revenue heals
    ///         another asset's senior hole (cross-asset socialization). Each
    ///         fill credits that claim's own seniors-of-record snapshot (the
    ///         `claimRefill` payout math is order-agnostic).
    /// @dev    Callable ONLY by the RevenueDistributor. CEI: bookkeeping first,
    ///         single CDT pull of `consumed` last (mirrors `refillSeniorClaim`,
    ///         audit T-5). Bounded by `MAX_RECAP_CLAIMS_PER_CALL`; a filled
    ///         claim is removed so the next iteration picks the new max.
    /// @return consumed CDT actually applied to holes (`≤ amount`).
    function refillLargestFirst(uint256 amount)
        external
        onlyRevenueDistributor
        nonReentrant
        returns (uint256 consumed)
    {
        if (amount == 0) return 0;

        uint256 remaining = amount;
        uint256 iters = 0;
        while (remaining > 0 && _openClaims.length > 0 && iters < MAX_RECAP_CLAIMS_PER_CALL) {
            (bytes32 a, uint256 e, uint256 outstanding) = _largestOpenClaim();
            if (outstanding == 0) break; // set non-empty but all zero (defensive)

            uint256 take = remaining > outstanding ? outstanding : remaining;
            outstandingClaim[e][a] = outstanding - take;
            totalOutstandingHole -= take;
            remaining -= take;
            consumed += take;
            emit SeniorClaimRefilled(a, e, take, outstanding - take);

            if (outstandingClaim[e][a] == 0) {
                _removeOpenClaim(a, e);
                // Only advance the per-asset FIFO cursor if we just filled the
                // OLDEST open epoch — largest-first may fill an out-of-order
                // epoch, and `_advanceOldestEpoch` assumes `e` is the oldest
                // (advancing from a non-oldest epoch would skip still-open
                // older claims).
                if (oldestOpenEpoch[a] == e) {
                    _advanceOldestEpoch(a, e);
                }
            }
            unchecked {
                ++iters;
            }
        }

        // Visibility: if we hit the per-call cap with holes still open, surface
        // it — the remainder heals on the next distribution (no silent stop).
        if (iters == MAX_RECAP_CLAIMS_PER_CALL && _openClaims.length > 0 && remaining > 0) {
            emit RecapClaimCapHit(_openClaims.length, remaining);
        }

        // CEI: pull only what was consumed, AFTER state is settled (T-5).
        if (consumed > 0) {
            cdt.safeTransferFrom(msg.sender, address(this), consumed);
            seniorRefillEscrow += consumed;
        }
    }

    /// @notice User-callable: drain accumulated refill entitlements across
    ///         all OPEN+CLOSED epochs since the user's last claim cursor.
    /// @dev    Audit T-2 fix: walks `lastClaimedEpoch[user][asset]+1 ..
    ///         min(epochId, cursor+MAX_EPOCHS_PER_CALL)`. New entrants
    ///         (`seniorJoinedAtEpoch > e`) earn nothing by construction.
    function claimRefill(bytes32 asset) external nonReentrant returns (uint256 paid) {
        address user = msg.sender;
        uint256 latest = epochId[asset];

        // [STEP 1: bound the loop with the per-user cursor.]
        uint256 start = lastClaimedEpoch[user][asset] + 1;
        if (start > latest) {
            return 0; // user is up to date; no new haircut since last claim
        }
        uint256 cap = start + MAX_EPOCHS_PER_CALL - 1;
        uint256 end = latest < cap ? latest : cap;
        // [/STEP 1]

        // [STEP 2: walk only NEW epochs. For each, lazily snapshot the
        //          user's share, then accumulate the delta entitlement.]
        uint256 owed;
        uint256 joined = seniorJoinedAtEpoch[asset][user];
        for (uint256 e = start; e <= end; e++) {
            uint256 totalShares = snapshotShares[e][asset];
            if (totalShares == 0) continue; // empty haircut (defensive)

            // We exclude new entrants here because BAD_DEBT_WATERFALL §5.3
            // mandates that depositors who join the senior tranche AFTER
            // the haircut earn zero refill from that haircut.
            if (joined != 0 && joined > e) continue;

            // [STEP 2a: lazy per-user snapshot if not already taken.]
            uint256 userShare = shareAtSnapshot[e][asset][user];
            if (!snapshotted[e][asset][user]) {
                // Invariant: senior share count is unchanged by the slash —
                // only the per-share base value drops. A pre-haircut user
                // who hasn't exited still holds their original share count.
                userShare = userTranches[user][asset][false];
                shareAtSnapshot[e][asset][user] = userShare;
                snapshotted[e][asset][user] = true;
            }
            // [/STEP 2a]
            if (userShare == 0) continue;

            // [STEP 2b: pro-rata entitlement = (consumed_so_far * share) / total.]
            uint256 initial = _initialResidualAt[e][asset];
            uint256 outstanding = outstandingClaim[e][asset];
            uint256 consumedSoFar = initial - outstanding;
            uint256 entitlement = (consumedSoFar * userShare) / totalShares;
            uint256 alreadyPaid = _epochClaimPaid[user][asset][e];
            if (entitlement > alreadyPaid) {
                uint256 delta = entitlement - alreadyPaid;
                // Epoch-level clamp: all holders together never take more
                // than this epoch actually consumed (see `_epochPaidTotal`).
                uint256 paidAll = _epochPaidTotal[e][asset];
                if (paidAll + delta > consumedSoFar) delta = consumedSoFar - paidAll;
                _epochPaidTotal[e][asset] = paidAll + delta;
                _epochClaimPaid[user][asset][e] = alreadyPaid + delta;
                owed += delta;
            }
            // [/STEP 2b]
        }
        // [/STEP 2]

        // [STEP 3: advance cursor. If we hit the per-call cap, leave the
        //          cursor at `end` so the next call resumes at end+1.
        //          If this epoch is still open (outstanding > 0) the user
        //          may want to call again later to harvest more refill —
        //          that's why we set cursor = end-1 when the last epoch is
        //          still partially-paid. PORT NOTE: we keep the per-epoch
        //          paid map populated so subsequent calls credit the delta
        //          even after the cursor advances past `e`.]
        if (end == latest) {
            // We've walked through to the newest epoch. If any open epoch
            // remains with outstanding > 0, future refills will create
            // new entitlements, but per-epoch state stays in
            // `_epochClaimPaid[user][asset][e]`. We CANNOT advance the
            // cursor past an open epoch — it must be visited again on a
            // future call to harvest residual refills. We branch here
            // because skipping an open epoch loses future entitlement.
            uint256 advanceTo = end;
            for (uint256 e = start; e <= end; e++) {
                if (outstandingClaim[e][asset] != 0) {
                    advanceTo = e == 0 ? 0 : e - 1;
                    break;
                }
            }
            lastClaimedEpoch[user][asset] = advanceTo;
        } else {
            // Hit the per-call cap before reaching latest. Advance to the
            // cap; remaining epochs come on the next call.
            lastClaimedEpoch[user][asset] = end;
        }
        // [/STEP 3]

        // [STEP 4: pay out (CEI ok — state already updated above).]
        if (owed > 0) {
            claimRefilled[user][asset] += owed;
            seniorRefillEscrow -= owed;
            cdt.safeTransfer(user, owed);
            emit SeniorClaimDrained(user, asset, owed);
        }
        // [/STEP 4]
        paid = owed;
    }

    /// @notice Acquisition view: total acquisition deposits.
    function acquisitionDepositTotal() external view returns (uint256) {
        return acquisitionDepositTotalValue;
    }

    /// @notice Lazy-snapshot any pending epochs for `user` against `asset`'s
    ///         current senior share. Called BEFORE any reduction of the
    ///         user's senior shares (exitVault).
    /// @dev    Audit T-3 fix: bounded by `lastMaterializedEpoch[user][asset]`
    ///         cursor and `MAX_EPOCHS_PER_CALL` cap. If the user has more
    ///         pending materializations than the cap, the leftover are
    ///         materialized lazily on subsequent calls or directly on
    ///         claimRefill.
    /// @notice REMEDIATION (senior refill over-claim, found 2026-09-27 by the
    ///         global-senior design review): `claimRefill` snapshots LAZILY
    ///         from the CURRENT share balance. A pre-haircut holder who TOPS
    ///         UP (enterVault / requestTrancheUpdate add-leg) before claiming
    ///         would be snapshotted at the inflated balance and over-claim —
    ///         draining other epochs' escrow. Pin the pre-mint balance first.
    ///         A never-joined user needs nothing: their join epoch (stamped on
    ///         this same mint) already excludes every past haircut.
    function _materializeBeforeMint(address user, bytes32 asset) internal {
        if (seniorJoinedAtEpoch[asset][user] != 0) _materializeSeniorSnapshots(user, asset);
    }

    function _materializeSeniorSnapshots(address user, bytes32 asset) internal {
        uint256 latest = epochId[asset];
        uint256 start = lastMaterializedEpoch[user][asset] + 1;
        if (start > latest) return; // nothing pending

        uint256 cap = start + MAX_EPOCHS_PER_CALL - 1;
        uint256 end = latest < cap ? latest : cap;

        uint256 currentSenior = userTranches[user][asset][false];
        uint256 joined = seniorJoinedAtEpoch[asset][user];
        for (uint256 e = start; e <= end; e++) {
            if (joined != 0 && joined > e) continue; // new entrant
            if (snapshotted[e][asset][user]) continue;
            shareAtSnapshot[e][asset][user] = currentSenior;
            snapshotted[e][asset][user] = true;
        }
        lastMaterializedEpoch[user][asset] = end;
    }

    // =================================================================
    // EnterVault — Quint:367-432
    // =================================================================

    /// @notice Deposit into one or more (asset, junior) tranches.
    /// @dev    Mirrors `EnterVault`. Acquisition path branches via the
    ///         caller equality check. Audit T-7 / T-5: `nonReentrant`;
    ///         CEI fixed by pulling funds BEFORE share credit (we still
    ///         require sum-match guard before transferFrom).
    /// @param  recipient        The credit recipient (zero ⇒ msg.sender).
    /// @param  fundsCdt         CDT funds offered (ERC20 transferFrom).
    /// @param  fundsPaired      Paired-asset funds offered (ERC20 transferFrom).
    /// @param  trancheAssets    Per-(asset, junior) tranche entries to fund.
    ///                          EMPTY (with the other two arrays) ⇒ the whole
    ///                          deposit becomes a GLOBAL SENIOR position: senior
    ///                          on every graduated collateral asset at `1/N`,
    ///                          auto-extending as assets graduate (owner ruling
    ///                          2026-09-27, docs/GLOBAL-SENIOR-TRANCHE-DESIGN.md).
    /// @param  trancheJunior    junior=true ⇒ junior tranche, false ⇒ senior.
    /// @param  trancheAmounts   Canonical 18-decimal stake value per entry;
    ///                          sum must equal fundsCdt plus the normalized
    ///                          paired-asset value.
    /// @param  affiliate        Optional affiliate (encoded as bytes32 of
    ///                          the affiliate address). Triggers an
    ///                          `add_affiliate_from_deposit`-style record.
    function enterVault(
        address recipient,
        uint256 fundsCdt,
        uint256 fundsPaired,
        bytes32[] calldata trancheAssets,
        bool[] calldata trancheJunior,
        uint256[] calldata trancheAmounts,
        bytes32 affiliate
    ) external nonReentrant stressCheckpointed {
        // [STEP 1: validate inputs and shape.]
        uint256 fundsPairedCanonical = _pairedToCanonical(fundsPaired);
        uint256 funds = fundsCdt + fundsPairedCanonical;
        if (funds == 0) revert ZeroAmount();
        if (trancheAssets.length != trancheJunior.length) revert WindowMalformed();
        if (trancheAssets.length != trancheAmounts.length) revert WindowMalformed();
        // [/STEP 1]

        // REMEDIATION (Stream 1 / Phase O): bootstrap any not-yet-registered
        // asset BEFORE the registered-asset validation gate. This is the
        // "capital-at-risk deposit triggers onboarding" path per
        // AUTONOMOUS_COLLATERAL §7. We call into LtvDisco's
        // `bootstrapAssetIfNeeded` — Disco handles the FoT probe + decimal
        // cache + V3-route enumeration + Collateral.maybeOnboard chain.
        // The call is idempotent on already-bootstrapped assets, so the
        // hot-path cost is one cold SLOAD-via-CALL when no bootstrap is
        // pending.
        //
        // WHY: defer to Disco's wrapper so the per-asset bootstrap logic
        // lives in one place. If Disco is unwired (`address(0)`), this is
        // a graceful no-op; the underlying `_requireValidCollateralAsset`
        // gate below will still revert for unknown assets — back-compat.
        if (ltvDiscoStream1 != address(0)) {
            for (uint256 i = 0; i < trancheAssets.length; i++) {
                try ILtvDiscoBootstrap(ltvDiscoStream1).bootstrapAssetIfNeeded(trancheAssets[i]) {}
                    catch {
                    // Defensive: a single asset's bootstrap failing should
                    // not block the entire entry. If the asset stays
                    // unregistered the downstream gate will revert anyway.
                }
            }
        }

        // REMEDIATION (P-20): validate each (asset) is a registered collateral
        // BEFORE any state mutation. Without this gate, callers can credit
        // tranches under unknown asset IDs and later siphon revenue via
        // `addRevenue` (P-4). Mirrors Rust `validate_collateral_denoms` at
        // /Users/EBmic/membrane-core/contracts/transmuter/src/contract.rs:1652-1673
        // — invoked at the head of `EnterVault` per Rust:376.
        //
        // WHY: this is the ONLY entrypoint that creates new (asset, junior)
        // tranches. If we fail-open here, downstream functions
        // (`addRevenue`, `requestTrancheUpdate`) will operate on a
        // non-existent collateral and the snapshot ledger can be polluted.
        for (uint256 i = 0; i < trancheAssets.length; i++) {
            _requireValidCollateralAsset(trancheAssets[i]);
        }

        // [STEP 2: resolve effective recipient + acquisition branch.]
        address effRec = recipient == address(0) ? msg.sender : recipient;
        bool isAcquisitionPath = config.acquisition_contract != address(0) && effRec == config.acquisition_contract;
        // [/STEP 2]

        // [STEP 3: per-tranche rate snapshot/assert is folded into
        //          `_creditTranche` (snapshot → mint → assert per entry).]

        // [STEP 4: pre-check sum BEFORE pulling tokens (CEI hygiene; audit
        //          T-7). If the sum mismatches we revert without moving
        //          funds.]
        //          Empty arrays = untranched (global senior): nothing to sum.
        if (trancheAssets.length != 0) {
            uint256 sumCheck;
            for (uint256 i = 0; i < trancheAssets.length; i++) {
                sumCheck += trancheAmounts[i];
            }
            if (sumCheck != funds) revert WindowMalformed();
        }
        // [/STEP 4]

        // [STEP 4b: CDT deposit limit (owner, 2026-10-28 board Q26-HOLD2 and
        //          2026-12-24 board Q295). Lenders may leave in either token and
        //          pay no fee, so a CDT deposit can become free USDC. The limit
        //          on CDT deposits is therefore the limit on free USDC pulled.
        //          It starts at zero and opens as CDT held outside the protocol
        //          ratchets the CapController cap up. Fails CLOSED: a zero cap
        //          and an unreadable cap both admit no CDT. No vault is exempt
        //          (owner, 2026-10-30, board Q26-PICKS), only the acquisition path.]
        if (!isAcquisitionPath && fundsCdt > 0 && address(capController) != address(0)) {
            (uint256 cap, uint256 base) = _cdtDepositBase(pairedSideTotal + fundsPairedCanonical);
            uint256 cdtAfter = lenderCdtNet + fundsCdt;
            if (cdtAfter > Math.mulDiv(cap, base, MembraneConstants.DECIMAL_FRACTIONAL)) {
                revert CapExceeded(cdtAfter, base, cap);
            }
        }
        // [/STEP 4b]

        // [STEP 4c: P-19 deposit-alignment gate (Rust ensure_deposit_alignment,
        //          contract.rs:1744-1793, wired at :385-392). Deposits must
        //          keep the pool's CDT/(CDT+paired) ratio within
        //          `compositionLeeway` of the effective target, or move it
        //          toward the target. This — not swap-side reservation — is
        //          how the pool's composition is steered: tranche capital IS
        //          the swap inventory (design intent, 2026-07-02).
        //          Gate mirrors Rust's condition (existing stake or
        //          acquisition deposits) and applies to acquisition-path
        //          deposits too, per Rust :385. Disabled while
        //          compositionLeeway == 0 (PORT NOTE on the field).]
        if (compositionLeeway > 0 && (totalTrancheStaked > 0 || acquisitionDepositTotalValue > 0)) {
            _ensureDepositAlignment(fundsCdt, fundsPairedCanonical);
        }
        // [/STEP 4c]

        // [STEP 5: pull funds via Tokenfactory.pull per SOLIDITY_PORT_GUIDE
        //          Translation Rule 1 — we mutate state in step 6, but the
        //          pull happens first so we know the deposit really landed.
        //          PORT NOTE: the prior port pulled CDT for the whole `funds`
        //          which silently treated paired-asset funds as CDT. We split.]
        if (fundsCdt > 0) {
            Tokenfactory.pull(cdt, msg.sender, address(this), fundsCdt);
        }
        if (fundsPaired > 0) {
            // We require pairedAsset to be set if non-zero paired deposit.
            if (address(pairedAsset) == address(0)) revert InvalidSwapFunds();
            Tokenfactory.pull(pairedAsset, msg.sender, address(this), fundsPaired);
        }
        // [/STEP 5]

        // [STEP 6: route the deposit; update bookkeeping per branch.]
        if (isAcquisitionPath) {
            acquisitionDepositTotalValue += funds;
        } else {
            userPrincipalBase[effRec] += funds;
        }
        // [/STEP 6]

        // [STEP 7: credit shares per entry (untranched ⇒ one GLOBAL SENIOR entry).]
        if (trancheAssets.length == 0) {
            _creditTranche(effRec, GLOBAL_SENIOR, false, funds);
        } else {
            for (uint256 i = 0; i < trancheAssets.length; i++) {
                _creditTranche(effRec, trancheAssets[i], trancheJunior[i], trancheAmounts[i]);
            }
        }
        // [/STEP 7]

        // [STEP 7b: LP denomination tracking + anti-depeg deposit counter.
        //           Acquisition deposits are excluded (acquisition contract manages its own accounting).
        if (!isAcquisitionPath && funds > 0) {
            // Track LP deposit composition: every VT is a proportional claim on the
            // contract's total staked value. The CDT fraction of any redeemed stake =
            // cdtSideTotal / totalTrancheStaked (contract-wide ratio, not deposit-time ratio).
            cdtSideTotal += fundsCdt;
            lenderCdtNet += fundsCdt;
            pairedSideTotal += fundsPairedCanonical;
            cumulativePairedDeposited += fundsPaired; // anti-depeg accumulator (monotone)
            emit CdtSideTotalsUpdated(cdtSideTotal, pairedSideTotal);
        }
        // [/STEP 7b]

        emit EnteredVault(msg.sender, effRec, fundsCdt, fundsPaired, affiliate);

        // [STEP 8: affiliate REGISTRATION per Rust:1342-1373 (audit P-7).
        //
        // REMEDIATION (SEV-3, phantom payment): this block used to compute
        // `affFee = funds * affiliate_fee / DECIMAL_FRACTIONAL`, add it to
        // `affiliatePaidCumulative`, and emit `AffiliatePaid(aff, affFee)` —
        // while transferring nothing. The PORT NOTE claimed routing happened
        // "via a separate revenue-distributor flow"; no such flow exists
        // (`RevenueDistributor.sol` has no affiliate surface, and
        // `affiliatePaidCumulative` had zero readers repo-wide). The event and
        // the counter therefore asserted a payment that never occurred.
        //
        // NOTE FOR READERS: this remediation does NOT start paying affiliates.
        // Affiliate deposits still pay out nothing; what changed is that the
        // contract no longer CLAIMS to have paid. This is honest bookkeeping,
        // not a restored payout. The payout gap is a live, unimplemented
        // feature — see OPEN SPEC ITEM below.
        //
        // The fee is not turned into a real transfer here because it is
        // unfunded and would break tranche conservation:
        //   * STEP 7 credits the FULL `funds` to `ts.total_staked` and
        //     `totalTrancheStaked`, and mints vault-token shares against the
        //     full `trancheAmounts[i]`. Nothing is withheld for an affiliate,
        //     so any CDT sent from here comes straight out of other LPs'
        //     backing: contract CDT would fall below the stake it collateralises
        //     while `totalTrancheStaked` stayed at the full deposit.
        //   * `funds == fundsCdt + normalized(fundsPaired)`. A pure paired-asset deposit
        //     would compute a fee off USDC and pay it in CDT the deposit never
        //     supplied.
        //   * `affiliate` is arbitrary caller input, so a depositor could name
        //     themselves and rebate their own deposit at the LPs' expense.
        // The working precedent in `LtvDisco` (LtvDisco.sol:1344-1374) pays out
        // of `claimed` — a realised CDT revenue stream that is not credited
        // anywhere else. `enterVault` has no such stream.
        //
        // The Rust reference agrees: `execute_enter_vault`
        // (membrane-core/contracts/transmuter/src/contract.rs:486-491) calls
        // ONLY `add_affiliate_from_deposit`, which registers the affiliate and
        // returns — no fee math, no counter, no payout. The fee block was a
        // port fabrication. Registration below is the faithful behaviour;
        // `_addAffiliateFromDeposit` emits `AffiliateRegistered`.
        //
        // OPEN SPEC ITEM: if affiliates are meant to earn on deposits, the fee
        // must be WITHHELD from `funds` before STEP 4's sum check and STEP 7's
        // share mint (so the depositor funds it), or accrued against a real
        // revenue stream. Both are spec changes, not bug fixes.]
        if (affiliate != bytes32(0)) {
            address aff = address(uint160(uint256(affiliate)));
            _addAffiliateFromDeposit(effRec, aff, config.affiliate_fee);
        }
        // [/STEP 8]

        // [STEP 9: rate assurance ran per entry inside `_creditTranche`.]
    }

    /// @notice Mint `amount` (CDT units) of `(asset, junior)` tranche shares to
    ///         `effRec`, with the per-tranche rate snapshot/assert around it.
    ///         Shared by the tranched and the untranched (global senior) paths.
    function _creditTranche(address effRec, bytes32 asset, bool junior, uint256 amount) internal {
        TrancheState storage ts = trancheStates[asset][junior];
        _snapshotRateAssurance(asset, junior, ts);
        if (!junior) _materializeBeforeMint(effRec, asset);
        // Tithe-ledger touch BEFORE the mint (materializes the
        // depositor's pending tithe, flushes their points) and read the
        // outstanding tithe D: the mint denominator is (T + D) so a new
        // deposit cannot scoop the pending boost (identity 2,
        // docs/SACRIFICE-TITHE-LEDGER.md). Unwired ledger => D = 0.
        uint256 dPending;
        {
            address led = sacrificeLedger;
            if (led != address(0)) {
                (uint256 fl,, uint256 dCur) = ISacrificeLedger(led).onTouch(
                    effRec, asset, junior
                );
                _flushPoints(effRec, fl);
                dPending = dCur;
            }
        }
        uint256 newShares;
        uint256 supply = ts.vault_token_supply;
        if (supply == 0) {
            // First depositor: 1:1 share-stake. No share has a claim, so any
            // stake still booked here is ownerless — a last holder's burn
            // rounding residue (yield into a share-less tranche is pooled at
            // credit time, see `_creditYield`). R40 review F1: it goes to the
            // shared swap-fee pot, never to this minter (a move must not
            // gain, I1).
            _poolOrphanStake(asset, junior, ts, 0);
            newShares = amount;
        } else {
            // R40 (I2): S > 0 with T + D == 0 is a WIPED tranche. Its shares
            // have no price. The legacy 1:1 mint here ignored S and handed
            // the new stake to the worthless shares. Revert instead (owner
            // ruling 2026-10-13: safety over liveness). A dust price below
            // 1e-9 counts as wiped too: minting at it explodes the share
            // count (amount * S / den) until exits overflow on `vt * T` and
            // the whole tranche is stuck. The tranche reopens when every
            // holder exits (S -> 0), or when revenue lifts the price — only
            // where revenue can reach it: NOT an explicit senior tranche the
            // global senior is exposed to (the s:E split sends it all to G at
            // s == 0), NOT the global senior itself (E == 0 at G == 0), and
            // the vaults never exit zero-value shares on their own. Such a
            // tranche stays closed to mints (owner ruling: safety over
            // liveness; a reset path is an open owner decision).
            uint256 den = ts.total_staked + dPending;
            if (den * MIN_MINT_PRICE_INV < supply) revert TrancheWiped(asset, junior);
            newShares = (amount * supply) / den;
        }
        // R40: never take stake for zero shares (inflation / rounding to 0).
        if (newShares == 0 && amount != 0) revert ZeroSharesMinted();
        ts.total_staked += amount;
        ts.vault_token_supply += newShares;
        totalTrancheStaked += amount;
        // Curator line: the SacrificeLedger must be wired before the first
        // share mint (`setSacrificeLedger` reverts once this is set).
        trancheHistoryStarted = true;
        userTranches[effRec][asset][junior] += newShares;
        if (sacrificeLedger != address(0)) {
            ISacrificeLedger(sacrificeLedger).onVtSet(
                effRec,
                asset,
                junior,
                userTranches[effRec][asset][junior]
            );
        }
        // Cost basis grows by the value staked (appreciation-points §).
        costBasis[effRec][asset][junior] += amount;

        // Track senior join-epoch for BAD_DEBT_WATERFALL §5.3.
        if (!junior) {
            uint256 currentEpoch = epochId[asset];
            if (seniorJoinedAtEpoch[asset][effRec] == 0) {
                seniorJoinedAtEpoch[asset][effRec] = currentEpoch + 1;
            }
        }
        _assertRateNonDecreasing(asset, junior);
    }

    // =================================================================
    // ExitVault — Quint:451-531 with intent gate (audit T-4 / P-2)
    // =================================================================

    /// @notice Withdraw shares across one or more (asset, junior) tranches.
    /// @dev    Junior exits and senior-during-onboarding exits require a
    ///         matching executed intent (`intentBudget`). The acquisition
    ///         contract is exempt (it has its own gate). The CDP is exempt
    ///         (debt-repayment path).
    function exitVault(
        address effectiveUser,
        address recipient,
        bytes32[] calldata trancheAssets,
        bool[] calldata trancheJunior,
        uint256[] calldata vtAmounts,
        WithdrawAs withdrawAs
    ) external nonReentrant stressCheckpointed {
        if (trancheAssets.length != trancheJunior.length) revert WindowMalformed();
        if (trancheAssets.length != vtAmounts.length) revert WindowMalformed();

        // [STEP 1: caller-auth — only the user themselves, contract self,
        //          acquisition contract, or CDP may invoke for `effectiveUser`.]
        bool isSelf = msg.sender == address(this);
        bool isAcquisition = config.acquisition_contract != address(0) && msg.sender == config.acquisition_contract;
        bool isCdp = msg.sender == config.cdp_contract;
        bool authOk = effectiveUser == msg.sender || isSelf || isAcquisition || isCdp;
        if (!authOk) revert NotIntentOwner();
        // [/STEP 1]

        // [STEP 2: per-tranche state mutation, with the intent gate before
        //          burning shares. The intent gate (audit T-4 / P-2) is the
        //          on-chain port of the Quint `tranche_entry_covered`
        //          predicate. Acquisition and CDP routes bypass the gate
        //          because they have their own auth surface.]
        for (uint256 i = 0; i < trancheAssets.length; i++) {
            TrancheState storage ts = trancheStates[trancheAssets[i]][trancheJunior[i]];
            _snapshotRateAssurance(trancheAssets[i], trancheJunior[i], ts);

            if (!isAcquisition && !isCdp) {
                // Hard onboarding lock first (AUTONOMOUS_COLLATERAL §2).
                _requireExitPermitted(effectiveUser, trancheAssets[i], trancheJunior[i], vtAmounts[i]);
                // Then consume an intent if junior OR senior-during-onboarding.
                _requireIntentCovered(effectiveUser, trancheAssets[i], trancheJunior[i], vtAmounts[i]);
            }

            // Burn at the exit price (shared with the R40 tranche move).
            uint256 stake =
                _burnShares(effectiveUser, trancheAssets[i], trancheJunior[i], vtAmounts[i]);

            // CDT-side and paired-side LP reduction (proportional to stake redeemed).
            // Uses contract-wide ratio: cdtReduction = stake * cdtSideTotal / prevTotal.
            // (totalTrancheStaked already decremented by stake above, so prevTotal = +stake.)
            if (!isAcquisition) _shrinkSideTotals(stake);

            // Audit T-13: decrement userPrincipalBase on exit to keep it in
            // sync with the user's active stake. We cap at the current
            // balance to avoid underflow if e.g. the user's principal base
            // was never bumped (acquisition path) or was diluted.
            if (!isAcquisition) {
                uint256 base = userPrincipalBase[effectiveUser];
                if (stake > base) userPrincipalBase[effectiveUser] = 0;
                else userPrincipalBase[effectiveUser] = base - stake;
            }

            address rcpt = recipient == address(0) ? effectiveUser : recipient;

            // [STEP 3b: denomination-choice payout (matches Rust calculate_withdrawal_assets).]
            // Stakes and CDT are canonical 18-decimal value. Paired balances
            // and transfers stay in the token's native integer denomination.
            if (stake > 0) {
                uint256 cdtBal = cdt.balanceOf(address(this));
                uint256 reserved = seniorRefillEscrow;
                uint256 cdtFree = cdtBal > reserved ? cdtBal - reserved : 0;
                uint256 pairedBalNative = address(pairedAsset) == address(0) ? 0 : _freePairedBalance();
                (uint256 cdtOut, uint256 pairedOutNative) =
                    _selectExitPayout(stake, cdtFree, pairedBalNative, withdrawAs);
                if (cdtOut > 0) {
                    if (!isAcquisition) _lowerLenderCdt(cdtOut);
                    Tokenfactory.send(cdt, rcpt, cdtOut);
                }
                if (pairedOutNative > 0) Tokenfactory.send(pairedAsset, rcpt, pairedOutNative);
                _assertPairedRevenueBacked();
            }
            // [/STEP 3b]

            if (isAcquisition) {
                if (stake > acquisitionDepositTotalValue) {
                    acquisitionDepositTotalValue = 0;
                } else {
                    acquisitionDepositTotalValue -= stake;
                }
            }

            emit ExitedVault(msg.sender, effectiveUser, rcpt, stake);
        }
        // [/STEP 3]

        // [STEP 4: rate-assurance post-condition on each touched tranche.]
        for (uint256 i = 0; i < trancheAssets.length; i++) {
            _assertRateNonDecreasing(trancheAssets[i], trancheJunior[i]);
        }
        // [/STEP 4]
    }

    /// @notice Burn `vt` of `user`'s `(asset, junior)` shares at the EXIT
    ///         price and return the stake they were worth. Debits supply,
    ///         stake and `totalTrancheStaked`; prorates cost basis out (and
    ///         awards realized appreciation as points); resets the senior
    ///         join-epoch on a full senior exit (T-10). The caller snapshots
    ///         and asserts the rate, and moves the CDT (or re-mints it).
    /// @dev    Extracted verbatim from `exitVault` so the R40 tranche move
    ///         prices its source leg exactly like an exit. The price is
    ///         rho = (T + D)/S via the tithe ledger (identity 1: the burn
    ///         leaves rho invariant; a sacrificer's payment is debited their
    ///         outstanding tithe). Unwired ledger => vt*T/S, bit-identical.
    function _burnShares(address user, bytes32 asset, bool junior, uint256 vt)
        internal
        returns (uint256 stake)
    {
        TrancheState storage ts = trancheStates[asset][junior];
        uint256 userBal = userTranches[user][asset][junior];
        if (vt > userBal) revert InsufficientShares(vt, userBal);

        // For senior exits, materialize pending epoch snapshots BEFORE
        // we reduce the user's senior share. Audit T-3 fix already
        // applies bounded-iteration cursor inside the function.
        if (!junior) _materializeSeniorSnapshots(user, asset);

        bool skipAward;
        {
            address led = sacrificeLedger;
            if (led != address(0)) {
                (uint256 pay, uint256 fl, bool wasSac) = ISacrificeLedger(led).onExit(
                    user, asset, junior, vt, ts.total_staked, ts.vault_token_supply
                );
                _flushPoints(user, fl);
                stake = pay;
                skipAward = wasSac;
            } else if (ts.vault_token_supply != 0) {
                stake = (vt * ts.total_staked) / ts.vault_token_supply;
            }
        }
        userTranches[user][asset][junior] = userBal - vt;
        _clampExitRight(user, asset, junior, userBal - vt);
        ts.vault_token_supply -= vt;
        ts.total_staked -= stake;
        totalTrancheStaked -= stake;

        // Realize share-price appreciation as Lender-class POINTS (never
        // funds; best-effort — cannot brick the exit). `userBal` is the
        // pre-burn share balance used to prorate cost basis. Award is
        // skipped for active sacrificers (their points flow through the
        // ledger flush — wiring ruling 2026-08-23); basis bookkeeping
        // always runs.
        _realizeAppreciation(user, asset, junior, vt, userBal, stake, skipAward);

        // Audit T-10: reset `seniorJoinedAtEpoch` on full senior exit
        // so re-entry post-haircut gets a fresh post-haircut join-epoch.
        if (!junior && userTranches[user][asset][false] == 0) {
            delete seniorJoinedAtEpoch[asset][user];
        }
    }

    // =================================================================
    // transmute — the 1:1 CDT↔paired swap (Rust:937-1094, audit P-1)
    // =================================================================

    /// @notice Swap CDT for paired-asset (or vice versa) at 1:1. Applies
    ///         `config.usage_fee` to non-allowlisted callers. Allowlisted
    ///         callers (governance-set + CDP) pay no fee. CDT→paired_asset
    ///         direction is restricted to the contract itself or the CDP.
    /// @dev    Rust source: `contract.rs:937-1094` `execute_transmute`.
    ///         Volume window + transmute history append per Rust:1026-1043.
    ///         Fee distribution branch on `send_swap_fee`:
    ///           true  → route to RevenueDistributor (we transfer the fee
    ///                   directly; the RevDist contract receives it and
    ///                   handles downstream routing).
    ///           false → accumulate into `undistributedFees`.
    ///         PORT NOTE: Rust uses `coin.denom` strings to segregate funds;
    ///         we accept explicit `cdtIn` boolean and a single `amount`
    ///         parameter. Translation Rule 1: funds are pulled inline via
    ///         Tokenfactory.pull and sent via Tokenfactory.send.
    /// @param  cdtIn      true ⇒ user offers CDT, receives pairedAsset.
    ///                    false ⇒ user offers pairedAsset, receives CDT.
    /// @param  amount     Offered amount.
    /// @param  recipient  Output recipient (zero ⇒ msg.sender).
    function transmute(bool cdtIn, uint256 amount, address recipient)
        external
        nonReentrant
        stressCheckpointed
        returns (uint256 received, uint256 fee)
    {
        // Public path: STEP-1 gate ON, no fee exemption, HP-13 utilization
        // curve + the STEP-2b monotone floor + accumulator increment ON.
        return _transmuteCore(cdtIn, amount, recipient, true, false, true);
    }

    /// @notice Shared swap engine behind the public `transmute` and the W4
    ///         vault draw/retire entrypoints. Flags select the caller policy:
    /// @param  gated       apply the STEP-1 CDT→paired restriction
    ///                     (self/CDP only). OFF for `drawForVault` — the
    ///                     registry check has already authorized the vault
    ///                     (HP-12: vaults reach CDT→USDC ONLY via drawForVault).
    /// @param  feeExempt   force zero fee (vault draw/retire; matches the CDP
    ///                     fee-exemption on the existing self/CDP path).
    /// @param  publicPath  true ⇒ this is the end-user swap: apply the HP-13
    ///                     utilization-curve fee on !cdtIn, enforce the STEP-2b
    ///                     monotone LP floor, and increment the accumulator.
    ///                     false ⇒ vault-internal flow: the retire path is
    ///                     EXEMPT from both the floor and the accumulator
    ///                     (HP-23 — budget is enforced by `retiredOf ≤ drawnOf`).
    function _transmuteCore(bool cdtIn, uint256 amount, address recipient, bool gated, bool feeExempt, bool publicPath)
        internal
        returns (uint256 received, uint256 fee)
    {
        if (amount == 0) revert InvalidSwapFunds();
        if (address(pairedAsset) == address(0)) revert InvalidSwapFunds();

        address rcpt = recipient == address(0) ? msg.sender : recipient;

        // [STEP 1: gate the CDT→paired direction to contract-self or CDP
        //          (Rust:958-964). The CDP redeems bad CDT for paired_asset.
        //          End-users go paired→CDT.]
        if (cdtIn && gated) {
            if (msg.sender != address(this) && msg.sender != config.cdp_contract) {
                revert CdtToPairedRestricted();
            }
        }
        // [/STEP 1]

        // [STEP 2: compute the fee per Rust:968-995. Allowlisted callers, the
        //          contract itself, and fee-exempt vault flows bypass the fee.
        //          For the public USDC→CDT path the flat `usage_fee` is
        //          REPLACED by the HP-13 utilization curve (=usage_fee at u=0,
        //          so existing flat-fee behaviour is preserved when no USDC LP
        //          has been swapped in). usage_fee==0 or ≥1.0 are both
        //          error-cases for non-exempt callers (Rust's strict policy).]
        bool exempt =
            feeExempt || swapAllowlist[msg.sender] || msg.sender == config.cdp_contract || msg.sender == address(this);

        uint256 effectiveOffered = amount;
        if (!exempt) {
            uint256 uf = (!cdtIn && publicPath) ? _currentUtilizationFeeWad() : config.usage_fee;
            if (uf == 0) revert UsageFeeZero();
            if (uf >= MembraneConstants.DECIMAL_FRACTIONAL) revert UsageFeeBlocks();
            fee = Math.mulDiv(amount, uf, MembraneConstants.DECIMAL_FRACTIONAL);
            effectiveOffered = amount - fee;
        }
        // [/STEP 2]

        // [STEP 2b: anti-depeg floor check (public path only).
        //           For USDC→CDT swaps (paired asset coming IN, CDT going OUT):
        //           cumulative USDC swapped in cannot exceed cumulative USDC deposited as LP.
        //           This prevents the swap pool from issuing CDT beyond its LP-backed capacity.
        //           Checked BEFORE the pull (CEI) so a revert does not strand funds.
        //           Only enforced if any USDC has been deposited as LP (cumulativePairedDeposited > 0).
        //           Vault retirement (publicPath == false) is EXEMPT (HP-23):
        //           its budget is bounded by `retiredOf ≤ drawnOf` instead.]
        if (!cdtIn && publicPath && cumulativePairedDeposited > 0) {
            // effectiveOffered = amount - fee = USDC entering the transmuter
            if (cumulativePairedSwappedIn + effectiveOffered > cumulativePairedDeposited) {
                revert ExceedsUsdcLpFloor(cumulativePairedSwappedIn + effectiveOffered, cumulativePairedDeposited);
            }
        }
        // [/STEP 2b]

        // [STEP 3: establish the single native/canonical conversion boundary.
        //          CDT input is canonical 18-decimal value; paired input and
        //          output stay in the token's native units. Canonical CDT dust
        //          below one native paired unit is left with the caller.]
        uint256 offeredUsed = amount;
        if (cdtIn) {
            received = _canonicalToPaired(effectiveOffered);
            effectiveOffered = _pairedToCanonical(received);
            offeredUsed = effectiveOffered + fee;
            if (received == 0) return (0, 0);
        } else {
            received = _pairedToCanonical(effectiveOffered);
            // Consume the fee plus only the native net amount represented by
            // `received`. For >18-decimal tokens, any sub-canonical residue
            // stays with the caller instead of being transferred for zero CDT.
            effectiveOffered = _canonicalToPaired(received);
            if (effectiveOffered == 0) return (0, 0);
            offeredUsed = effectiveOffered + fee;
        }

        // [STEP 3b: pull funds in the offered denom (Rule 1).]
        if (cdtIn) {
            Tokenfactory.pull(cdt, msg.sender, address(this), offeredUsed);
        } else {
            Tokenfactory.pull(pairedAsset, msg.sender, address(this), offeredUsed);
        }
        // [/STEP 3b]

        // [STEP 4: 1:1 swap math. We branch on direction.]
        if (cdtIn) {
            // Offer CDT, receive pairedAsset. We must have enough paired
            // balance on hand to honor the swap.
            //
            // [L11 reconciliation] This comment previously said "net of
            // `deployedPairedAsset`", and audit L11 flagged the missing
            // netting as an unenforced safety property. The COMMENT was wrong,
            // not the code: `deployedPairedAsset` counts paired that has
            // ALREADY LEFT the contract for a deployment venue (incremented
            // where the venue receives it, in STEP 6 below), so
            // `balanceOf(this)` already excludes it. Subtracting it again would
            // double-count and under-report swap capacity. Do not "fix" this by
            // adding the netting.
            uint256 pairedBal = _freePairedBalance();
            if (pairedBal < received) revert InsufficientPairedBalance();
        } else {
            // Offer paired, receive CDT. We must have CDT balance.
            uint256 cdtBal = cdt.balanceOf(address(this));
            // REMEDIATION (P-19 full fix, supersedes the Track 1.D interim
            // bound; design-intent correction 2026-07-02): reserve ONLY the
            // senior-refill escrow. Tranche capital is deliberately
            // swappable — all Transmuter assets are tranched and providing
            // `transmute` counterparty liquidity is how stakers earn their
            // yield (usage fees + revenue), alongside bad-debt absorption.
            // Stake is a denomination-blind VALUE claim; exits pay via the
            // proportional/preferred-with-fallback split, not in-kind.
            //
            // The audit's B-2 "siphon" framing assumed stake must be
            // exit-guaranteed in CDT; that is not the design. Staker
            // protections are (a) the usage fee, (b) the USDC LP floor
            // (STEP 2b), and (c) the P-19 deposit-alignment gate in
            // `enterVault` STEP 4c, which steers composition by gating
            // what may ENTER. The interim bound (escrow + ALL of
            // `totalTrancheStaked`) over-reserved — stake includes
            // paired-side value — and drove swap capacity to ~0,
            // effectively disabling the product.
            //
            // Accepted residual (spec'd): during a paired-asset depeg,
            // tranche LPs bear the depeg on swapped-in flow, bounded by
            // the LP floor and compensated by fees — inherent peg-pool LP
            // exposure.
            uint256 reserved = seniorRefillEscrow;
            uint256 cdtAvail = cdtBal > reserved ? cdtBal - reserved : 0;
            if (cdtAvail < received) revert InsufficientPairedBalance();
        }
        // [/STEP 4]

        // [STEP 5: send the received side to rcpt (Rule 1).]
        if (cdtIn) {
            Tokenfactory.send(pairedAsset, rcpt, received);
            _assertPairedRevenueBacked();
        } else {
            Tokenfactory.send(cdt, rcpt, received);
        }
        // [/STEP 5]

        // [STEP 6: deployment-venue accounting (Rust:1010-1019). When the
        //          caller is an allowlisted deployment venue, we track the
        //          paired-asset deployment delta.]
        if (deploymentVenue[msg.sender]) {
            if (cdtIn) {
                // CDT in / paired out → outflow from contract → INCREASE
                // deployed paired (paired asset deployed to a venue).
                deployedPairedAsset += received;
            } else {
                // paired in / CDT out → INFLOW of paired (venue returns).
                if (offeredUsed >= deployedPairedAsset) deployedPairedAsset = 0;
                else deployedPairedAsset -= offeredUsed;
            }
        }
        // [/STEP 6]

        // [STEP 7: append transmute history + roll volume window.]
        _appendTransmuteSnapshot(cdtIn, offeredUsed, received);
        _applyVolumeUpdate(
            cdtIn ? offeredUsed : 0, // cdt_swapped
            cdtIn ? 0 : received, // cdt_received
            cdtIn ? 0 : offeredUsed, // paired_swapped
            cdtIn ? received : 0 // paired_received
        );
        // [/STEP 7]

        // [STEP 8: fee distribution. Branches on `send_swap_fee`.]
        if (fee > 0) {
            _distributeFeeFromSwap(cdtIn, fee);
        }
        // [/STEP 8]

        // Commit anti-depeg accumulator and notify CapController. Only the
        // public path consumes recall budget; vault retirement (HP-23) is
        // exempt from the accumulator (see STEP 2b).
        if (!cdtIn && publicPath) {
            cumulativePairedSwappedIn += effectiveOffered; // USDC actually entering (paired - fee)
        }
        if (address(capController) != address(0)) {
            // Best-effort: a broken CapController must not block swaps.
            // nonReentrant guards re-entry; the CapController only writes to its own ring buffer.
            try capController.updateOnSwap(cdt.balanceOf(address(this)), cdt.totalSupply()) {} catch {}
        }

        emit Transmuted(msg.sender, rcpt, cdtIn, offeredUsed, received, fee);
    }

    // =================================================================
    // W4 — per-vault draw/retire budget (ITransmuterDrawTracker, HP-12/13/23)
    // =================================================================

    /// @notice SET-ONCE curator-registry wiring (owner-gated, house sink
    ///         convention — re-pointing reverts `RegistryAlreadyWired`).
    ///         While `curatorRegistry == 0` the draw/retire entrypoints
    ///         revert `NotWired` (never no-op).
    function setCuratorRegistry(address registry) external onlyOwner {
        if (registry == address(0)) revert ZeroAddress();
        if (curatorRegistry != address(0)) revert RegistryAlreadyWired();
        // Legacy draw-only registry mocks predate the redemption seam and have
        // no getter. Treat an absent getter exactly like the supported zero
        // engine configuration; any returned nonzero engine is fully bound.
        (bool engineOk, bytes memory engineData) =
            registry.staticcall(abi.encodeCall(ICuratorRegistryMin.redemptionEngine, ()));
        address engine = engineOk && engineData.length >= 32 ? abi.decode(engineData, (address)) : address(0);
        if (engine != address(0)) {
            if (engine.code.length == 0) revert InvalidRedemptionEngine(engine);
            IRedemptionEngine bound = IRedemptionEngine(engine);
            address actualAsset = bound.servedAsset();
            if (actualAsset != address(pairedAsset)) {
                revert RedemptionEngineAssetMismatch(address(pairedAsset), actualAsset);
            }
            uint8 actualDecimals = bound.servedAssetDecimals();
            if (actualDecimals != pairedAssetDecimals) {
                revert RedemptionEngineDecimalsMismatch(pairedAssetDecimals, actualDecimals);
            }
            uint256 actualScale = bound.pairedScale();
            if (actualScale != pairedScale) {
                revert RedemptionEngineScaleMismatch(pairedScale, actualScale);
            }
            address actualTransmuter = bound.transmuter();
            if (actualTransmuter != address(this)) {
                revert RedemptionEngineTransmuterMismatch(address(this), actualTransmuter);
            }
            redemptionEngine = engine;
        }
        curatorRegistry = registry;
        emit CuratorRegistrySet(registry);
    }

    /// @notice SET-ONCE PointsSystem wiring (owner-gated, house sink
    ///         convention — re-pointing reverts `RegistryAlreadyWired`).
    ///         While `points == 0`, exits skip appreciation-point awards and
    ///         behave exactly as before wiring (cost basis is still tracked so
    ///         wiring later stays correct). POINTS ONLY — no funds move.
    function setPointsSystem(address points_) external onlyOwner {
        if (points_ == address(0)) revert ZeroAddress();
        if (points != address(0)) revert RegistryAlreadyWired();
        points = points_;
        emit PointsSystemSet(points_);
    }

    /// @notice SET-ONCE stress-controller wiring (R16; same house convention).
    function setStressController(address controller) external onlyOwner {
        if (controller == address(0)) revert ZeroAddress();
        // try/catch cannot catch a call to a codeless address, and this slot
        // is SET-ONCE: an EOA here would brick every checkpointed flow forever.
        if (controller.code.length == 0) revert StressControllerNotContract();
        if (stressController != address(0)) revert RegistryAlreadyWired();
        stressController = controller;
        emit StressControllerSet(controller);
    }

    modifier stressCheckpointed() {
        _stressCheckpoint();
        _;
        _stressCheckpoint();
    }

    function _stressCheckpoint() internal {
        address sc = stressController;
        if (sc != address(0)) {
            try ILiquidityStressIndex(sc).checkpoint() {} catch {}
        }
    }

    /// @notice Realize tranche share-price appreciation for a share exit and
    ///         award it as Lender-class POINTS (never funds). Prorates the
    ///         user's cost basis out by the fraction of shares exited (floor),
    ///         so `realized = stake - basisOut` is the appreciation being
    ///         given up. Awards the depositor the full realized amount and
    ///         each registered affiliate `realized * affiliate_fee` (total
    ///         ratio capped at 100% defensively). Every points call is
    ///         best-effort (`try/catch`) so an exit can NEVER brick on points.
    /// @dev    Called from EVERY share-burning exit path (`exitVault`,
    ///         `drawForLiquidation`, `repayUserDebt`). Basis is reduced even
    ///         when `points == 0` so post-wiring accounting stays correct.
    function _realizeAppreciation(
        address user,
        bytes32 asset,
        bool junior,
        uint256 vtExited,
        uint256 vtBefore,
        uint256 stake,
        bool skipAward
    ) internal {
        // Prorate basis out (floor). basisOut <= basis since vtExited <= vtBefore.
        // Basis bookkeeping ALWAYS runs (it must stay correct across r
        // flips); only the AWARD is skipped for active sacrificers, whose
        // points flow through the tithe-ledger flush instead (wiring ruling
        // 2026-08-23 -- the ledger owns sacrifice only).
        uint256 basis = costBasis[user][asset][junior];
        uint256 basisOut = vtBefore == 0 ? 0 : MembraneMath.mulRatio(basis, vtExited, vtBefore);
        costBasis[user][asset][junior] = basis - basisOut;

        if (skipAward) return;
        address pts = points;
        if (pts == address(0)) return;
        uint256 realized = stake > basisOut ? stake - basisOut : 0;
        if (realized == 0) return;

        _awardRealized(pts, user, realized);
    }

    /// @dev Award bundle for a realized appreciation amount: the depositor
    ///      gets Lender-class weight for the FULL `realized` (any sacrifice
    ///      multiplier is internal to PointsSystem — we always pass the full
    ///      pre-sacrifice value), and each registered affiliate gets
    ///      `realized * affiliate_fee` (cumulative ratio capped at 100%
    ///      defensively). Every call is best-effort (`try/catch`) so no
    ///      caller can brick on points. EXIT-REALIZATION ONLY (owner ruling
    ///      2026-08-20): sacrifice settlements award the depositor directly
    ///      and never route through this affiliate bundle.
    function _awardRealized(address pts, address user, uint256 realized) internal {
        if (pts.code.length == 0) return;
        // Depositor: Lender-class weight for the realized appreciation.
        try IPointsAwardable(pts).awardLenderRevenue(user, realized) {} catch {}

        // Registered affiliates: Lender-class weight = realized * feeRatio,
        // cumulative ratio capped at DECIMAL_FRACTIONAL (100%) defensively.
        AffiliateRecord[] storage list = affiliates[user];
        uint256 len = list.length;
        uint256 ratioUsed;
        for (uint256 i = 0; i < len; i++) {
            uint256 fee = list[i].affiliate_fee;
            uint256 remaining = MembraneConstants.DECIMAL_FRACTIONAL - ratioUsed;
            if (fee > remaining) fee = remaining;
            ratioUsed += fee;
            if (fee != 0) {
                uint256 affPts = MembraneMath.mulRatio(realized, fee, MembraneConstants.DECIMAL_FRACTIONAL);
                if (affPts != 0) {
                    try IPointsAwardable(pts)
                        .awardAffiliateFee(list[i].affiliate_address, affPts, PointsSystem.Class.Lender) {}
                        catch {}
                }
            }
            if (ratioUsed >= MembraneConstants.DECIMAL_FRACTIONAL) break;
        }
    }

    /// @notice SET-ONCE SacrificeLedger wiring (owner-gated, house sink
    ///         convention -- re-pointing reverts `RegistryAlreadyWired`).
    ///         While `sacrificeLedger == 0` every ledger hook is skipped and
    ///         all tranche math is bit-identical to the pre-ledger code.
    function setSacrificeLedger(address ledger_) external onlyOwner {
        if (ledger_ == address(0)) revert ZeroAddress();
        if (sacrificeLedger != address(0)) revert RegistryAlreadyWired();
        // The ledger owns the canonical share-time history from the first
        // share mutation. Late wiring would make pre-existing lender ownership
        // impossible to reconstruct exactly, so fail before accepting it.
        if (totalTrancheStaked != 0) revert ExistingTrancheStake(totalTrancheStaked);
        if (trancheHistoryStarted) revert TrancheHistoryAlreadyStarted();
        if (ledger_.code.length == 0) revert InvalidSacrificeLedger(ledger_);
        (bool ok, bytes memory result) = ledger_.staticcall(abi.encodeCall(ISacrificeLedger.transmuter, ()));
        if (!ok || result.length != 32) revert InvalidSacrificeLedger(ledger_);
        address bound = abi.decode(result, (address));
        if (bound != address(this)) {
            revert SacrificeLedgerBindingMismatch(ledger_, address(this), bound);
        }
        sacrificeLedger = ledger_;
        emit SacrificeLedgerSet(ledger_);
    }

    /// @dev Outstanding sacrifice tithe D for a tranche (0 when the ledger
    ///      is unwired). The one quoted rate everywhere is (T + D)/S.
    function _dOf(bytes32 asset, bool junior) internal view returns (uint256) {
        address led = sacrificeLedger;
        if (led == address(0)) return 0;
        return ISacrificeLedger(led).currentD(asset, junior);
    }

    /// @dev Best-effort Lender-class award of a ledger points flush (the
    ///      full yield share the tithe accrual measured; multiplier is
    ///      internal to PointsSystem). Never bricks the caller.
    function _flushPoints(address user, uint256 amount) internal {
        if (amount == 0) return;
        address pts = points;
        if (pts.code.length == 0) return;
        try IPointsAwardable(pts).awardLenderRevenue(user, amount) {} catch {}
    }

    /// @notice Preview what a full exit pays `user` RIGHT NOW for this
    ///         tranche position: `claim = vt * rho - d` with
    ///         rho = (T + D)/S and d the user's outstanding tithe debt
    ///         (docs/SACRIFICE-TITHE-LEDGER.md). There are NO pending
    ///         burns in the tithe design -- `vtBalance` is always the raw
    ///         share balance and `pendingBurnVt` is always 0 (kept for
    ///         ABI continuity with the retired settlement-burn design).
    ///         While the ledger is unwired this is the legacy vt*T/S.
    /// @return vtBalance     The user's share balance (unchanged by exits'
    ///                       ledger touches -- no burns).
    /// @return stakeValue    The CDT value a full exit pays right now.
    /// @return pendingBurnVt Always 0 (no settlement burns exist).
    function previewSettledBalance(address user, bytes32 asset, bool junior)
        external
        view
        returns (uint256 vtBalance, uint256 stakeValue, uint256 pendingBurnVt)
    {
        TrancheState storage ts = trancheStates[asset][junior];
        uint256 vt = userTranches[user][asset][junior];
        vtBalance = vt;
        pendingBurnVt = 0;
        if (vt == 0 || ts.vault_token_supply == 0) {
            return (vt, 0, 0);
        }
        address led = sacrificeLedger;
        if (led == address(0)) {
            stakeValue = (vt * ts.total_staked) / ts.vault_token_supply;
        } else {
            (stakeValue,) = ISacrificeLedger(led).claimOf(user, asset, junior, ts.total_staked, ts.vault_token_supply);
        }
    }

    /// @inheritdoc ITransmuterDrawTracker
    /// @dev    HP-12: the ONLY entrypoint through which a curator vault can
    ///         terminate the CDT→USDC (draw) direction — the public
    ///         `transmute` gate still admits self/CDP only. Auth: the caller
    ///         must be a listed curator vault (`isListed(msg.sender)`).
    ///         Fee-exempt (like the CDP path). Bounded by live paired balance
    ///         — partial is NOT allowed (HP-51 direction): reverts
    ///         `InsufficientPairedBalance` on shortfall (the vault checks
    ///         first). `drawnOf[vault]` grows by the CDT converted; profits
    ///         never decrease it (HP-23).
    function drawForVault(uint256 cdtIn) external nonReentrant stressCheckpointed returns (uint256 usdcOut) {
        // The paired token's native decimals define the amount this draw can
        // actually deliver. Canonical CDT dust below one paired atom remains
        // with the vault and therefore creates no Transmuter exposure.
        uint256 canonicalDrawn = _pairedToCanonical(_canonicalToPaired(cdtIn));
        uint256 drawnAfter = drawnOf[msg.sender] + canonicalDrawn;
        uint256 closed = retiredOf[msg.sender] + redeemedOf[msg.sender];
        uint256 postDrawExposure = drawnAfter - closed;

        // Registry observes the proposed exposure before coverage so the first
        // draw receives its B=1 bootstrap rate. Any later failure rolls this
        // checkpoint back with the surrounding transaction.
        _requireListedVault(true, postDrawExposure);
        // cdtIn=true swap: vault transfers CDT in, receives USDC. gated=false
        // (registry-authorized), feeExempt=true, publicPath=false.
        (usdcOut,) = _transmuteCore(true, cdtIn, msg.sender, false, true, false);
        drawnOf[msg.sender] = drawnAfter;
        emit VaultDrawn(msg.sender, canonicalDrawn, usdcOut, drawnAfter);
    }

    /// @notice Fresh-mint carry ingress. The Cdp is the sole caller and `vault`
    ///      is both the fixed paired-output destination and exposure key. Full
    ///      post-draw bond/bridge/phi coverage is checked before CDT is pulled
    ///      or paired value leaves this contract.
    function drawCarryForVault(address vault, uint256 cdtIn)
        external
        onlyCdp
        nonReentrant
        stressCheckpointed
        returns (uint256 pairedOut)
    {
        uint256 canonicalDrawn = _pairedToCanonical(_canonicalToPaired(cdtIn));
        if (canonicalDrawn != cdtIn || canonicalDrawn == 0) revert InvalidSwapFunds();
        uint256 drawnAfter = drawnOf[vault] + canonicalDrawn;
        uint256 closed = retiredOf[vault] + redeemedOf[vault];
        uint256 postDrawExposure = drawnAfter - closed;
        _requireListedVaultFor(vault, true, postDrawExposure);
        (pairedOut,) = _transmuteCore(true, cdtIn, vault, false, true, false);
        drawnOf[vault] = drawnAfter;
        emit VaultDrawn(vault, canonicalDrawn, pairedOut, drawnAfter);
    }

    /// @inheritdoc ITransmuterDrawTracker
    /// @dev    USDC→CDT within the vault's budget. Reverts
    ///         `RetireExceedsBudget` if `retiredOf + usdcIn > drawnOf`
    ///         (HP-23: external-USDC deposits create NO retirement budget).
    ///         Fee-exempt AND exempt from the STEP-2b monotone LP floor +
    ///         accumulator (vault-internal debt-retirement flow); the public
    ///         !cdtIn path keeps both.
    function retireForVault(uint256 usdcIn) external nonReentrant stressCheckpointed returns (uint256 cdtOut) {
        _requireListedVault(false, 0);
        uint256 canonicalRetired = _pairedToCanonical(usdcIn);
        uint256 retiredAfter = retiredOf[msg.sender] + canonicalRetired;
        uint256 redeemed = redeemedOf[msg.sender];
        uint256 drawn = drawnOf[msg.sender];
        if (redeemed > drawn || retiredAfter > drawn - redeemed) {
            uint256 closedAfter =
                retiredAfter > type(uint256).max - redeemed ? type(uint256).max : retiredAfter + redeemed;
            revert RetireExceedsBudget(closedAfter, drawnOf[msg.sender]);
        }
        // !cdtIn swap: vault transfers USDC in, receives CDT. feeExempt=true,
        // publicPath=false ⇒ no floor, no accumulator increment.
        (cdtOut,) = _transmuteCore(false, usdcIn, msg.sender, false, true, false);
        retiredOf[msg.sender] = retiredAfter;
        // Per-call invariant (HP-23): a vault never retires more than it drew.
        if (retiredOf[msg.sender] > drawnOf[msg.sender] - redeemedOf[msg.sender]) {
            revert InvariantViolation_RetireGtDraw(msg.sender);
        }
        _syncRedemptionExposure(msg.sender);
        emit VaultRetired(msg.sender, usdcIn, cdtOut, retiredAfter);
    }

    /// @inheritdoc ITransmuterDrawTracker
    /// @dev Liquidation recall may recover more paired value than the vault's
    ///      remaining draw exposure. That unencumbered remainder still needs a
    ///      trusted paired→CDT conversion, but must not increase `retiredOf`.
    ///      Like retirement, this path is fee-free and does not consume the
    ///      public utilization accumulator.
    function convertRecallForVault(uint256 pairedIn) external nonReentrant stressCheckpointed returns (uint256 cdtOut) {
        _requireListedVault(false, 0);
        address primaryFactory = ICuratorRegistryMin(curatorRegistry).vaultFactory();
        if (!ICuratorVaultFactoryMin(primaryFactory).isFactoryVault(msg.sender)) {
            revert NotPrimaryCuratorVault(msg.sender);
        }
        (cdtOut,) = _transmuteCore(false, pairedIn, msg.sender, false, true, false);
    }

    /// @notice Redeem up to `vtAmount` of the caller's internal tranche shares
    ///         for the paired asset through the curator redemption ladder.
    /// @dev Wallet CDT is never accepted as authority. The caller's native
    ///      `userTranches` balance and the same onboarding/intent gates as
    ///      `exitVault` authorize the request. CDT is fronted only from the
    ///      escrow-free Transmuter balance; the engine returns any unserved
    ///      amount before this function burns the exact share value served.
    function redeemTrancheShares(
        bytes32 asset,
        bool junior,
        uint256 vtAmount,
        address recipient,
        uint256 minPairedOut,
        uint256 maxVaults
    ) external nonReentrant stressCheckpointed returns (uint256 pairedOut, uint256 sharesBurned, uint256) {
        if (vtAmount == 0) revert ZeroAmount();
        _requireValidCollateralAsset(asset);

        address user = msg.sender;
        uint256 userBal = userTranches[user][asset][junior];
        if (vtAmount > userBal) revert InsufficientShares(vtAmount, userBal);

        // Preserve the hard onboarding gate before any external value move.
        // The exact intent budget is consumed only after service reveals the
        // exact shares that will be burned, so a partial fill preserves the
        // unserved shares and their remaining exit authorization.
        _requireExitPermitted(user, asset, junior, vtAmount);

        TrancheState storage ts = trancheStates[asset][junior];
        uint256 supply = ts.vault_token_supply;
        uint256 staked = ts.total_staked;
        if (supply == 0 || staked == 0 || userBal == 0) {
            if (minPairedOut != 0) revert RedemptionSlippageExceeded(0, minPairedOut);
            return (0, 0, 0);
        }

        // A partial share request owns the same fraction of the user's full
        // net claim. This bound guarantees the later ceil-rounded inverse
        // burn cannot exceed `vtAmount`, including sacrifice-tithe debt.
        uint256 fullClaim = userStakeCdt(user, asset, junior);
        uint256 routeAmount = MembraneMath.mulRatio(fullClaim, vtAmount, userBal);

        uint256 cdtBal = cdt.balanceOf(address(this));
        uint256 freeCdt = cdtBal > seniorRefillEscrow ? cdtBal - seniorRefillEscrow : 0;
        if (routeAmount > freeCdt) routeAmount = freeCdt;
        if (routeAmount == 0) {
            if (minPairedOut != 0) revert RedemptionSlippageExceeded(0, minPairedOut);
            return (0, 0, 0);
        }

        address engine = redemptionEngine;
        if (engine == address(0)) revert NotWired();

        uint256 beforeCdt = cdtBal;
        cdt.forceApprove(engine, routeAmount);
        uint256 canonicalServed;
        uint256 unused;
        (pairedOut, canonicalServed, unused) = IRedemptionEngine(engine)
            .routeRedemption(recipient == address(0) ? user : recipient, routeAmount, minPairedOut, maxVaults);
        cdt.forceApprove(engine, 0);

        if (canonicalServed > routeAmount || unused != routeAmount - canonicalServed) {
            revert RedemptionAccountingMismatch(routeAmount, canonicalServed, unused);
        }
        if (
            !DecimalNormalizer.isCanonicalRepresentable(pairedOut, pairedAssetDecimals)
                || canonicalServed
                    != DecimalNormalizer.toCanonical(pairedOut, pairedAssetDecimals, Math.Rounding.Floor)
        ) {
            revert RedemptionAccountingMismatch(routeAmount, canonicalServed, unused);
        }
        uint256 afterCdt = cdt.balanceOf(address(this));
        if (afterCdt < beforeCdt - canonicalServed) {
            revert RedemptionAccountingMismatch(routeAmount, canonicalServed, unused);
        }
        if (canonicalServed == 0) return (0, 0, 0);

        _snapshotRateAssurance(asset, junior, ts);
        if (!junior) _materializeSeniorSnapshots(user, asset);
        // Snapshot materialization does not alter shares today, but re-read so
        // the ordering remains safe if that implementation evolves.
        userBal = userTranches[user][asset][junior];

        bool skipAward;
        address led = sacrificeLedger;
        if (led != address(0)) {
            (bool ok, uint256 vtBurn, uint256 net, uint256 fl, bool wasSac) =
                ISacrificeLedger(led).onDrawShares(user, asset, junior, canonicalServed, staked, supply);
            _flushPoints(user, fl);
            if (!ok || canonicalServed > net) {
                revert RedemptionAccountingMismatch(routeAmount, canonicalServed, unused);
            }
            sharesBurned = vtBurn;
            skipAward = wasSac;
        } else {
            sharesBurned = Math.mulDiv(canonicalServed, supply, staked, Math.Rounding.Ceil);
        }

        if (sharesBurned > vtAmount || sharesBurned > userBal) {
            revert RedemptionBurnExceedsRequested(sharesBurned, vtAmount);
        }

        // Match exitVault's authorization semantics, but consume only the
        // share amount actually leaving after a partial curator fill.
        _requireIntentCovered(user, asset, junior, sharesBurned);

        userTranches[user][asset][junior] = userBal - sharesBurned;
        _clampExitRight(user, asset, junior, userBal - sharesBurned);
        ts.vault_token_supply = supply - sharesBurned;
        ts.total_staked = staked - canonicalServed;
        totalTrancheStaked -= canonicalServed;

        _realizeAppreciation(user, asset, junior, sharesBurned, userBal, canonicalServed, skipAward);

        {
            uint256 previousTotal = totalTrancheStaked + canonicalServed;
            if (previousTotal > 0) {
                uint256 cdtReduction = MembraneMath.mulRatio(canonicalServed, cdtSideTotal, previousTotal);
                cdtSideTotal = cdtSideTotal > cdtReduction ? cdtSideTotal - cdtReduction : 0;
                uint256 pairedReduction = canonicalServed > cdtReduction ? canonicalServed - cdtReduction : 0;
                pairedSideTotal = pairedSideTotal > pairedReduction ? pairedSideTotal - pairedReduction : 0;
            }
            uint256 base = userPrincipalBase[user];
            userPrincipalBase[user] = canonicalServed > base ? 0 : base - canonicalServed;
        }

        if (!junior && userTranches[user][asset][false] == 0) {
            delete seniorJoinedAtEpoch[asset][user];
        }

        _assertRateNonDecreasing(asset, junior);
        emit TrancheSharesRedeemed(
            user, recipient == address(0) ? user : recipient, asset, junior, sharesBurned, pairedOut
        );
        return (pairedOut, sharesBurned, canonicalServed);
    }

    /// @notice Close curator-vault exposure for paired assets actually served
    ///         to an authenticated share redemption. Auth is the immutable
    ///         engine stored by the set-once curator registry.
    /// @dev Intentionally not `nonReentrant`: the engine calls back while
    ///      `redeemTrancheShares` holds the guard. The single trusted caller
    ///      can only increase this bounded monotone ledger.
    function recordVaultRedemption(address vault, uint256 amount) external {
        address engine = redemptionEngine;
        if (engine == address(0)) revert NotWired();
        if (msg.sender != engine) {
            revert NotRedemptionEngine();
        }
        if (amount == 0) revert ZeroAmount();

        uint256 redeemedAfter = redeemedOf[vault] + amount;
        uint256 closeAfter = retiredOf[vault] + redeemedAfter;
        uint256 drawn = drawnOf[vault];
        if (closeAfter > drawn) revert RedemptionExceedsExposure(closeAfter, drawn);
        redeemedOf[vault] = redeemedAfter;
        _syncRedemptionExposure(vault);
        emit VaultRedemptionRecorded(vault, amount, redeemedAfter);
    }

    /// @notice Live curator use of Transmuter paired-asset liquidity.
    function liveVaultExposure(address vault) external view override returns (uint256) {
        return _liveVaultExposure(vault);
    }

    function _liveVaultExposure(address vault) internal view returns (uint256) {
        uint256 drawn = drawnOf[vault];
        uint256 closed = retiredOf[vault] + redeemedOf[vault];
        return drawn > closed ? drawn - closed : 0;
    }

    /// @inheritdoc ITransmuterDrawTracker
    function currentUtilizationFeeWad() external view returns (uint256) {
        return _currentUtilizationFeeWad();
    }

    /// @notice HP-13 congestion curve. Utilization `u = swappedIn / deposited`
    ///         (WAD, ∈ [0,1] by the STEP-2b floor). Fee scales convexly:
    ///         `fee = baseFee + (MAX_USAGE_FEE − baseFee)·u²`, computed with
    ///         floor `mulDiv` (u² = u·u/1e18). Monotone in u, equals
    ///         `baseFee` at u=0 (reduces to the flat fee, preserving legacy
    ///         behaviour and existing fixtures) and `MAX_USAGE_FEE` at u=1;
    ///         never exceeds the cap. Curve params are code constants
    ///         (`config.usage_fee` as the floor, `MAX_USAGE_FEE` as the
    ///         ceiling). Cites HP-13 / CAPITAL_LOSS_SURFACE HP-A5.
    function _currentUtilizationFeeWad() internal view returns (uint256) {
        uint256 baseFee = config.usage_fee;
        uint256 maxFee = MembraneConstants.MAX_USAGE_FEE;
        uint256 deposited = cumulativePairedDeposited;
        if (deposited == 0) return baseFee; // u = 0
        uint256 wad = MembraneConstants.DECIMAL_FRACTIONAL;
        uint256 u = MembraneMath.mulRatio(cumulativePairedSwappedIn, wad, deposited);
        if (u > wad) u = wad; // defensive clamp (floor guarantees u ≤ 1e18)
        uint256 uSq = MembraneMath.mulRatio(u, u, wad); // u²/1e18, WAD
        if (maxFee <= baseFee) return baseFee; // usage_fee is capped at MAX_USAGE_FEE
        return baseFee + MembraneMath.mulRatio(maxFee - baseFee, uSq, wad);
    }

    /// @dev W4 auth helper: caller must be a wired-and-listed curator vault.
    function _requireListedVault(bool requireRedemptionCapable, uint256 postDrawExposure) internal {
        _requireListedVaultFor(msg.sender, requireRedemptionCapable, postDrawExposure);
    }

    function _requireListedVaultFor(address vault, bool requireRedemptionCapable, uint256 postDrawExposure)
        internal
    {
        address reg = curatorRegistry;
        if (reg == address(0)) revert NotWired();
        if (!ICuratorRegistryMin(reg).isListed(vault)) {
            revert NotListedVault(vault);
        }
        if (requireRedemptionCapable && !ICuratorRegistryMin(reg).redemptionExposed(vault)) {
            revert VaultNotRedemptionCapable(vault);
        }
        if (requireRedemptionCapable) {
            uint256 owed = ICuratorRegistryMin(reg).owedPhi(vault);
            if (owed != 0) revert OutstandingPhi(vault, owed);
            // This proposed-state callback must precede coverage enforcement:
            // Registry bootstraps a first exposure at avoidance and computes
            // the bridge floor from `postDrawExposure`. A failed coverage
            // check or token movement reverts the checkpoint atomically.
            ICuratorRegistryMin(reg).syncRedemptionExposure(vault, postDrawExposure);
            address escrow = ICuratorRegistryMin(reg).curatorBondEscrow(vault);
            if (escrow == address(0)) revert MissingCuratorBondEscrow(vault);
            if (escrow.code.length == 0) revert InvalidCuratorBondEscrow(vault, escrow);
            uint256 tracked = ICuratorRegistryMin(reg).trackedAum(vault);
            ICuratorBondEscrow(escrow).enforceCoverage(tracked, postDrawExposure);
        }
    }

    /// @dev Hard callback: failure reverts the surrounding token movement and
    ///      authoritative ledger write, so Registry weight cannot drift.
    function _syncRedemptionExposure(address vault) internal {
        ICuratorRegistryMin(curatorRegistry).syncRedemptionExposure(vault, _liveVaultExposure(vault));
    }

    // =================================================================
    // W6 Stage 2 — transmuter-as-liquidator supply side
    // =================================================================

    /// @notice SET-ONCE wiring to the `LqProfileRegistry` (owner-gated, house
    ///         sink convention). While zero, `toggleLqBid`/`untoggleLqBid`
    ///         revert `NotWired`.
    function setLqRegistry(address registry) external onlyOwner {
        if (registry == address(0)) revert ZeroAddress();
        if (lqRegistry != address(0)) revert AlreadyWired();
        lqRegistry = registry;
        emit LqRegistrySet(registry);
    }

    /// @notice SET-ONCE wiring to the liquidation consumer (Stage 3's
    ///         `LiquidationEngine`) — the sole `drawForLiquidation` caller.
    ///         Owner-gated; re-pointing reverts `AlreadyWired`.
    function setLiquidationConsumer(address consumer) external onlyOwner {
        if (consumer == address(0)) revert ZeroAddress();
        if (liquidationConsumer != address(0)) revert AlreadyWired();
        liquidationConsumer = consumer;
        emit LiquidationConsumerSet(consumer);
    }

    /// @notice HP-49: elect `amount` (CDT) of your OWN (asset, junior) tranche
    ///         position to bid in the LiquidationQueue at premium `tier`.
    ///
    ///         This creates/grows an ORDINARY LQ BID WHOSE OWNER IS YOU
    ///         (`Bid.user == msg.sender`). It is consumed pro-rata with every
    ///         other bid at that premium — escrowed or virtual, junior or senior,
    ///         no priority — and the collateral it wins is YOURS, claimed with
    ///         the normal `LiqQueue.claimLiquidations`. The tranche earns nothing
    ///         from it.
    ///
    ///         Until a fill, the stake is NOT moved: it keeps its tranche
    ///         revenue-share + waterfall role AND backs the bid (HP-49
    ///         double-dip). On a fill, the consumed CDT comes OFF THIS POSITION —
    ///         principal spent, converted into your collateral claim (Liquity
    ///         stability-pool semantics).
    ///         HP-50 (owner ruling 2026-07-22) — THE QUEUE ASSET IS DECOUPLED
    ///         FROM THE TRANCHE ASSET. The stake comes from
    ///         `userStakeCdt(msg.sender, trancheAsset, junior)`; the bid lands in
    ///         queue `queueAsset` at `tier`. A WETH-tranche stake can therefore
    ///         back WBTC liquidations, and the SAME stake can back several legs
    ///         at once: one principal committed IN FULL to every leg it elects,
    ///         NOT split across them. A fill on one leg eagerly shrinks the
    ///         believed depth on all the others (the queue does this).
    /// @dev    Bound: `elected_on_this_leg <= userStakeCdt(user, trancheAsset,
    ///         junior)` — PER LEG, deliberately not summed. Enforced by the
    ///         QUEUE (`LiqQueue.submitVirtualBid`), which is where the per-leg
    ///         ledger lives; keeping a mirror here would go stale the moment a
    ///         fill or a cross-leg patch touched it. The registry clamps every
    ///         fill to the pot's `usableCdt × 80%` on top, so the election is a
    ///         NOTIONAL commitment — never an overstatement of real backing.
    function toggleLqBid(bytes32 trancheAsset, bool junior, bytes32 queueAsset, uint256 tier, uint256 amount) external {
        if (amount == 0) revert ZeroAmount();
        address queue = liquidationConsumer;
        if (lqRegistry == address(0) || queue == address(0)) revert NotWired();

        // The bid record lives in the QUEUE, owned by the depositor. The queue
        // also drives the registry's depth ledger + HP-51 pot clamp, because the
        // eager cross-leg patch has to touch OTHER slots' seeds too.
        ILqVirtualBid(queue).submitVirtualBid(queueAsset, tier, amount, msg.sender, junior, trancheAsset);
        emit LqBidToggled(msg.sender, trancheAsset, junior, tier, amount, queueAsset);
    }

    /// @notice Retract `amount` of your own LQ bid on `(queueAsset, tier)` backed
    ///         by your `(trancheAsset, junior)` position. Reverts if the live bid
    ///         is smaller than `amount` (a fill may already have consumed part of
    ///         it — read the live size with `LiqQueue.virtualBidOf`).
    function untoggleLqBid(bytes32 trancheAsset, bool junior, bytes32 queueAsset, uint256 tier, uint256 amount)
        external
    {
        if (amount == 0) revert ZeroAmount();
        address queue = liquidationConsumer;
        if (lqRegistry == address(0) || queue == address(0)) revert NotWired();

        uint256 retracted =
            ILqVirtualBid(queue).retractVirtualBid(queueAsset, tier, msg.sender, junior, amount, trancheAsset);
        if (retracted < amount) revert LqBidUnderflow(amount, retracted);

        emit LqBidUntoggled(msg.sender, trancheAsset, junior, tier, retracted, queueAsset);
    }

    /// @notice `user`'s LIVE election on one leg — i.e. the remaining size of
    ///         their own LQ bid in that premium slot. Reads the QUEUE, which is
    ///         the single per-leg ledger (a mirror here would go stale the
    ///         moment a fill, or a fill on ANOTHER leg, consumed the bid).
    function lqElected(address user, bytes32 trancheAsset, bool junior, bytes32 queueAsset, uint256 tier)
        external
        view
        returns (uint256)
    {
        address queue = liquidationConsumer;
        if (queue == address(0)) return 0;
        (, uint256 amount) = ILqVirtualBid(queue).virtualBidOf(queueAsset, tier, user, junior, trancheAsset);
        return amount;
    }

    /// @notice The CDT value of `user`'s (asset, junior) position at the live
    ///         share rate — the same pricing `exitVault` pays out at.
    function userStakeCdt(address user, bytes32 asset, bool junior) public view returns (uint256) {
        TrancheState memory ts = trancheStates[asset][junior];
        if (ts.vault_token_supply == 0) return 0;
        // With the tithe ledger wired this is the user's NET claim
        // (vt*rho - d) -- exactly what `drawForLiquidation` will honour, so
        // the LQ election bound can never overstate drawable capacity
        // ("understatement is safe; overstatement is queue insolvency").
        address led = sacrificeLedger;
        if (led != address(0)) {
            (uint256 claim,) =
                ISacrificeLedger(led).claimOf(user, asset, junior, ts.total_staked, ts.vault_token_supply);
            return claim;
        }
        return MembraneMath.mulRatio(userTranches[user][asset][junior], ts.total_staked, ts.vault_token_supply);
    }

    /// @notice W6 Stage 3 (OWNER-CORRECTED 2026-07-22) — the LiquidationQueue
    ///         draws `cdtAmount` of CDT to fill `user`'s own LQ bid.
    ///
    ///         THE CONSUMED CDT COMES OFF `user`'s TRANCHE POSITION. This is the
    ///         whole point of the correction: previously the CDT was transferred
    ///         out while the tranche ledger still claimed it, so physical CDT
    ///         left and a later `seniorRefillEscrow` reservation could be made
    ///         against CDT that was gone (`invariant_escrow_is_backed`, C6).
    ///
    ///         Accounting (mirrors `exitVault`'s own pricing at
    ///         `stake = vt * total_staked / vault_token_supply`):
    ///           vtBurn = ceil(drawn * vault_token_supply / total_staked)
    ///           userTranches[user][asset][junior] -= vtBurn
    ///           vault_token_supply               -= vtBurn
    ///           total_staked                     -= drawn
    ///         CEIL on the share burn keeps the share rate NON-DECREASING for
    ///         every other depositor (the drawing user eats the rounding dust),
    ///         so `_assertRateNonDecreasing` still holds — but now HONESTLY: the
    ///         claim on the CDT left with the CDT.
    /// @dev    Auth: `msg.sender == liquidationConsumer` (SET-ONCE). The draw is
    ///         CLAMPED to what `user` actually still owns and returns what it
    ///         honoured; the queue attributes collateral off the RETURN value, so
    ///         a depositor who exited since electing simply under-delivers
    ///         (partial fill, never phantom).
    /// @return drawn CDT actually sent (`<= cdtAmount`).
    function drawForLiquidation(address user, bytes32 asset, bool junior, uint256 cdtAmount)
        external
        nonReentrant
        stressCheckpointed
        returns (uint256 drawn)
    {
        if (cdtAmount == 0) revert ZeroAmount();
        if (liquidationConsumer == address(0)) revert NotWired();
        if (msg.sender != liquidationConsumer) revert NotLiquidationConsumer();

        TrancheState storage ts = trancheStates[asset][junior];
        _snapshotRateAssurance(asset, junior, ts);

        uint256 supply = ts.vault_token_supply;
        uint256 staked = ts.total_staked;
        uint256 userBal = userTranches[user][asset][junior];
        if (supply == 0 || staked == 0 || userBal == 0) return 0;

        // For senior draws, materialize pending epoch snapshots BEFORE reducing
        // the senior share (audit T-3, mirrors `exitVault`).
        if (!junior) _materializeSeniorSnapshots(user, asset);
        // Defensive re-read. NOTE: in the CURRENT implementation
        // `_materializeSeniorSnapshots` only writes snapshot bookkeeping
        // (shareAtSnapshot/snapshotted/lastMaterializedEpoch) and never
        // mutates `userTranches` — the earlier design where it applied
        // balance haircuts directly is gone. The sacrifice settlement
        // above, however, DOES burn shares, so the re-read stays correct
        // and necessary.
        userBal = userTranches[user][asset][junior];
        if (userBal == 0) return 0;

        drawn = cdtAmount > staked ? staked : cdtAmount;

        // [F5 fix] Clamp the draw to the ESCROW-FREE CDT balance. The CDT paid
        // out at the tail of this function must never come from the
        // senior-refill escrow: `_transmuteCore`'s paired→CDT leg already nets
        // it (the P-19 block above `InsufficientPairedBalance`), but this path
        // did not, so a draw against a paired-heavy pool could push
        // `cdt.balanceOf(this)` BELOW `seniorRefillEscrow` — leaving the escrow
        // unbacked and bricking `claimRefill` for senior claimants who have
        // already taken a haircut. That is the harm C6 was filed for, reached
        // through a function C6's fix and its tests do not cover.
        //
        // CLAMP, do not revert. Partial fill is this function's established
        // contract (it already clamps to `staked` above and to `userBal`
        // below, and returns 0 in three early-exit cases), and the consumer is
        // built for it: LqProfileRegistry:1577 takes `got` from this return and
        // credits `filled += got` where `got <= share`, under the stated
        // invariant that "understatement is safe (bids under-fill);
        // overstatement is queue insolvency". A revert here would propagate
        // through `drawForLeg` -> `legConsume` -> `liquidate` and brick the
        // whole liquidation walk for every bidder in the slot, not just the
        // short leg.
        {
            uint256 cdtBalNow = cdt.balanceOf(address(this));
            uint256 reservedNow = seniorRefillEscrow;
            uint256 cdtFreeNow = cdtBalNow > reservedNow ? cdtBalNow - reservedNow : 0;
            if (drawn > cdtFreeNow) drawn = cdtFreeNow;
            if (drawn == 0) return 0;
        }

        // Share burn sized at rho = (T + D)/S NET of the user's tithe debt
        // via the ledger (ceil: the drawing user eats the rounding dust so
        // the rate stays non-decreasing for everyone else). Unwired ledger
        // => legacy ceil at the gross rate, bit-identical.
        uint256 vtBurn;
        bool skipAward;
        {
            address led = sacrificeLedger;
            if (led != address(0)) {
                (, uint256 vtB, uint256 net, uint256 fl, bool wasSac) =
                    ISacrificeLedger(led).onDrawShares(user, asset, junior, drawn, staked, supply);
                _flushPoints(user, fl);
                if (net == 0) return 0;
                if (drawn > net) drawn = net; // net-claim clamp (mirrors legacy userBal clamp)
                vtBurn = vtB;
                skipAward = wasSac;
            } else {
                // CEIL: burn at least the proportional shares, so the post-draw
                // rate is >= the pre-draw rate for everyone who did NOT participate.
                vtBurn = (drawn * supply + staked - 1) / staked;
                if (vtBurn > userBal) {
                    // Clamp to what this depositor actually still owns; re-price
                    // the CDT DOWN (floor) so the burn still covers it.
                    vtBurn = userBal;
                    drawn = (vtBurn * staked) / supply;
                    if (drawn == 0) return 0;
                }
            }
        }
        if (vtBurn > userBal) vtBurn = userBal; // defensive vs mirror drift

        userTranches[user][asset][junior] = userBal - vtBurn;
        _clampExitRight(user, asset, junior, userBal - vtBurn);
        ts.vault_token_supply = supply - vtBurn;
        ts.total_staked = staked - drawn;
        totalTrancheStaked -= drawn;

        // Realize appreciation on the involuntarily-drawn shares as POINTS
        // (basis MUST be prorated out here or remaining basis goes stale;
        // best-effort award, never bricks the liquidation walk).
        _realizeAppreciation(user, asset, junior, vtBurn, userBal, drawn, skipAward);

        // HP-50: the election ledger lives in the QUEUE, which shrinks the
        // filled leg AND eagerly shrinks every OTHER leg of the same principal
        // inside this same call — so the "believed depth <= stake" bound
        // survives the fill with no mirror to patch here.

        // LP-composition ledger: the drawn leg is CDT, priced like an exit.
        _shrinkSideTotals(drawn);
        _lowerLenderCdt(drawn);
        {
            uint256 base = userPrincipalBase[user];
            userPrincipalBase[user] = drawn > base ? 0 : base - drawn;
        }

        // Audit T-10 parity: a fully-consumed senior position re-joins fresh.
        if (!junior && userTranches[user][asset][false] == 0) {
            delete seniorJoinedAtEpoch[asset][user];
        }

        Tokenfactory.send(cdt, msg.sender, drawn);

        _assertRateNonDecreasing(asset, junior);
        emit LiquidationDrawn(user, asset, junior, drawn);
    }

    /// @notice Permissionless: distribute accumulated `undistributedFees`
    ///         proportionally across all tranches that hold stake.
    /// @dev    Rust:771-823. Iterates the touched (asset, junior) tuples
    ///         supplied by caller; the last entry is credited any rounding
    ///         remainder. PORT NOTE: Rust iterates ALL tranches via storage
    ///         range; EVM has no efficient iteration so we accept the
    ///         tuple-list as input. Caller must enumerate via the
    ///         (off-chain) tranche registry — INCLUDING the global senior
    ///         tranche `(GLOBAL_SENIOR, false)` whenever it holds stake, or the
    ///         call is not full-coverage and the remainder stays undistributed.
    function distributeSwapFees(bytes32[] calldata assets, bool[] calldata juniors)
        external
        nonReentrant
    {
        if (assets.length != juniors.length) revert WindowMalformed();
        // REMEDIATION (SEV-1, permissionless pot annihilation): two EMPTY
        // arrays satisfied the only shape check above, skipped BOTH early
        // returns (`undist != 0`, `totalStaked != 0`), ran a zero-iteration
        // distribution loop, and then fell into an UNCONDITIONAL
        // `undistributedFees = 0`. Any address could therefore delete the
        // entire accrued swap-fee pot: the CDT stayed in the contract but
        // ceased to be claimable by any tranche. The same hole was reachable
        // with a single zero-staked tranche (the `continue` below).
        //
        // The fix has three parts, all of which are needed:
        //   (i)   reject the degenerate empty shape outright;
        //   (ii)  STEP 0 measures how much of `totalTrancheStaked` the
        //         caller-supplied list actually covers, so the
        //         "last entry absorbs the remainder" rule — which is only
        //         sound for a COMPLETE enumeration — applies only on full
        //         coverage. Without this, a caller passing a single low-stake
        //         tranche was handed 100% of the pot (`i == assets.length - 1`
        //         is true at i == 0): targeted misappropriation, not just
        //         annihilation;
        //   (iii) STEP 2 retires only what was actually handed out.
        if (assets.length == 0) revert WindowMalformed();
        uint256 undist = undistributedFees;
        if (undist == 0) {
            emit SwapFeesDistributed(0, 0);
            return;
        }
        uint256 totalStaked = totalTrancheStaked;
        if (totalStaked == 0) {
            emit SwapFeesDistributed(0, undist);
            return;
        }

        // [STEP 0: coverage + duplicate analysis, BEFORE any mutation.
        //          `coveredStaked` is summed from pre-mutation stakes.
        //          Duplicates are rejected: a repeated tuple would be paid
        //          twice (the second read sees the already-credited stake)
        //          and would also corrupt the coverage measurement.
        //          O(n^2), but `n` is the tranche count and the caller pays.]
        uint256 coveredStaked;
        for (uint256 i = 0; i < assets.length; i++) {
            for (uint256 k = 0; k < i; k++) {
                if (assets[k] == assets[i] && juniors[k] == juniors[i]) revert WindowMalformed();
            }
            coveredStaked += trancheStates[assets[i]][juniors[i]].total_staked;
        }
        // Full coverage ⇒ the supplied list enumerates every staked tranche,
        // so the Rust remainder-to-last rule (Rust:799-803) is legitimate and
        // the pot is emptied exactly — preserving the pre-existing behaviour
        // for well-formed calls.
        //
        // `>=` rather than `==`: covering MORE than the global total means the
        // global accumulator is desynced from the per-tranche states. Treating
        // that as full coverage is the SAFE branch — the last entry then takes
        // exactly `undist - distributed`, so the pot is conserved to the wei.
        // Over-distribution remains impossible regardless: the STEP 2
        // subtraction is checked, so any run whose shares exceed `undist`
        // reverts the whole call rather than minting stake from nothing.
        bool fullCoverage = coveredStaked >= totalStaked;
        // [/STEP 0]

        // [STEP 1: walk each tranche; compute share via multiply_ratio.]
        uint256 distributed;
        for (uint256 i = 0; i < assets.length; i++) {
            TrancheState storage ts = trancheStates[assets[i]][juniors[i]];
            // R40 review F1: a share-less tranche cannot take yield.
            if (ts.total_staked == 0 || ts.vault_token_supply == 0) continue;

            uint256 share;
            if (fullCoverage && i == assets.length - 1) {
                // Last entry receives the remainder to absorb rounding loss
                // (Rust:799-803). Only sound under full coverage. If the
                // caller puts a zero-staked tranche last it is skipped by the
                // `continue` above and the rounding dust simply STAYS in
                // `undistributedFees` — conserved and claimable by a later
                // call, never destroyed.
                share = undist - distributed;
            } else {
                share = (undist * ts.total_staked) / totalStaked;
            }
            // Same crediting (tithe hook, rate witness) as addRevenue.
            _creditYield(assets[i], juniors[i], share);
            distributed += share;
        }
        // [/STEP 1]

        // [STEP 2: retire ONLY what was actually distributed; anything the
        //          supplied list did not reach stays claimable. `distributed`
        //          can never exceed `undist`: with duplicates rejected and
        //          `coveredStaked <= totalStaked`, the proportional shares sum
        //          to at most `undist`, and the full-coverage remainder branch
        //          is exactly `undist - distributed`.]
        uint256 remaining = undist - distributed;
        undistributedFees = remaining;
        emit SwapFeesDistributed(distributed, remaining);
        // [/STEP 2]
    }

    /// @notice Anyone-callable: deposit CDT/paired into a tranche to bump
    ///         its `total_staked` (rate-rise mechanism). Rust:724-767.
    /// @dev    We accept ONLY CDT here in the Solidity port — pairedAsset
    ///         revenue must first transmute (see `transmute`) to keep
    ///         downstream rate-history math homogeneous.
    function addRevenue(bytes32 asset, bool junior, uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        // REMEDIATION (P-20): reject ghost-asset revenue inflows. Without this,
        // a caller can credit a never-onboarded asset's tranche and later
        // collect via `exitVault` against the bogus tranche state. Rust ref:
        // contracts/transmuter/src/contract.rs:1652-1673.
        _requireValidCollateralAsset(asset);
        Tokenfactory.pull(cdt, msg.sender, address(this), amount);

        // Senior revenue is shared with the GLOBAL senior tranche in the same
        // `s : E` ratio `_absorbSeniorLayer` uses for loss (design memo §4.2):
        // a tranche earns exactly where it bears loss. Floor ⇒ ≤ 1 wei to the
        // explicit tranche, the same side as the loss floor.
        uint256 gsCut;
        if (!junior) {
            // Only the RevenueDistributor's credit is borrower-paid interest;
            // a donation must not buy exposure (design memo §3). Recorded
            // BEFORE the split so an asset's first revenue is already shared.
            if (msg.sender == config.revenue_distributor) _recordGsWeight(asset, amount);
            uint256 e = _gsExposure(asset);
            if (e > 0) {
                gsCut = (amount * e) / (trancheStates[asset][false].total_staked + e);
                _creditYield(GLOBAL_SENIOR, false, gsCut);
            }
        }
        _creditYield(asset, junior, amount - gsCut);
    }

    /// @notice Raise one tranche's `total_staked` by `amount` of yield (rate
    ///         goes UP: more stake / same supply). Shared by `addRevenue` and
    ///         `distributeSwapFees`.
    function _creditYield(bytes32 asset, bool junior, uint256 amount) internal {
        if (amount == 0) return;
        TrancheState storage ts = trancheStates[asset][junior];
        // R40 review F1/F1b/F6: yield into a tranche with no shares has no
        // owner. Booked as stake, the first mint would take it whole; refused,
        // the RevenueDistributor would hold it until a 1-wei holder flushes
        // it to themselves (`flushHeld` is permissionless), and an orphan-dust
        // tranche would block the s:E senior credit it shares. So it goes to
        // the swap-fee pot, which `distributeSwapFees` spreads over the
        // tranches that have holders, together with any orphan stake.
        if (ts.vault_token_supply == 0) {
            _poolOrphanStake(asset, junior, ts, amount);
            return;
        }
        _snapshotRateAssurance(asset, junior, ts);
        // Tithe-ledger yield hook BEFORE the stake bump (dY = R/S uses the
        // unchanged supply; T is read by the ledger only at touches).
        if (sacrificeLedger != address(0)) {
            ISacrificeLedger(sacrificeLedger).onYield(asset, junior, amount, ts.vault_token_supply);
        }
        ts.total_staked += amount;
        totalTrancheStaked += amount;
        emit RevenueAdded(asset, junior, amount);
        _assertRateNonDecreasing(asset, junior);
    }

    /// @dev R40 review F1/F1b: move `extra` (CDT already in the pool) plus any
    ///      stake still booked on a share-less tranche to `undistributedFees`.
    ///      Side tallies are untouched: the CDT stays in the pool, as for yield.
    function _poolOrphanStake(bytes32 asset, bool junior, TrancheState storage ts, uint256 extra) internal {
        uint256 orphan = ts.total_staked;
        if (orphan != 0) {
            ts.total_staked = 0;
            totalTrancheStaked -= orphan;
        }
        uint256 pooled = orphan + extra;
        if (pooled == 0) return;
        undistributedFees += pooled;
        emit OrphanStakePooled(asset, junior, pooled);
    }

    /// @notice Accept fee-free paired-asset revenue from RevenueDistributor.
    /// @dev `amount` is denominated in the paired token's native units. This is
    ///      custody only: allocation to junior/senior tranches is intentionally
    ///      deferred until the lender-bridge economics are specified.
    function acceptPairedRevenue(uint256 amount) external onlyRevenueDistributor {
        if (amount == 0) revert ZeroAmount();
        if (address(pairedAsset) == address(0)) revert NotWired();

        uint256 balanceBefore = pairedAsset.balanceOf(address(this));
        Tokenfactory.pull(pairedAsset, msg.sender, address(this), amount);
        uint256 received = pairedAsset.balanceOf(address(this)) - balanceBefore;
        if (received != amount) revert PairedTransferMismatch(amount, received);

        unallocatedPairedRevenue += received;
        _assertPairedRevenueBacked();
        emit PairedRevenueAccepted(msg.sender, received, unallocatedPairedRevenue);
    }

    // =================================================================
    // RepayUserDebt — Rust:1146-1222 (audit P-3)
    // =================================================================

    /// @notice REMEDIATION (P-3): port `repay_user_debt`. Debits the caller's
    ///         tranche share by the CDT-equivalent of `cdtAmount` and forwards
    ///         that CDT to the CDP as a repayment against `positionId`.
    ///
    /// Rust ref: /Users/EBmic/membrane-core/contracts/transmuter/src/contract.rs:1146-1222
    ///   `execute_repay_user_debt`. The Rust version delegates to
    ///   `execute_exit_vault` (which only pays in CDT) and then dispatches
    ///   a `CDP_ExecuteMsg::Repay` Wasm message with `funds = [coin(cdt)]`.
    ///   The Solidity port collapses both legs into this function:
    ///     - Burn the share-equivalent of `cdtAmount` directly off the user's
    ///       `userTranches[user][asset][junior]` (saves the round-trip + the
    ///       per-call gas of `exitVault`'s loop).
    ///     - Approve CDP for `cdtAmount` and call `ICdpRepay.repay(...)`
    ///       (Translation Rule 3 / 4 — wasm message → interface call,
    ///       Bank funds → ERC20 approve+transferFrom inside CDP.repay).
    ///
    /// AUTH: `msg.sender == positionOwner` matches Rust:1156-1160.
    ///
    /// PORT NOTE: Rust handles a refund branch (`cdt_withdrawn > actual_repayment`).
    /// The Solidity port avoids the refund path entirely by computing the
    /// exact share burn that produces `cdtAmount` of stake (we round UP on
    /// shares so the user is debited at-least-`cdtAmount` worth — net rate-
    /// assurance impact is zero or positive). The CDP itself refunds any
    /// over-payment relative to the position's outstanding debt (see
    /// Cdp.repay STEP 1 / parity M-6) — that refund goes to msg.sender
    /// (the Transmuter), and we forward it back to the user.
    ///
    /// @param positionId  CDP position to repay against.
    /// @param asset       Tranche asset to debit.
    /// @param junior      true ⇒ debit junior tranche, false ⇒ senior tranche.
    /// @param cdtAmount   CDT-equivalent stake to consume from the user's tranche.
    function repayUserDebt(uint256 positionId, bytes32 asset, bool junior, uint256 cdtAmount) external nonReentrant {
        // [STEP 1: input validation + ghost-asset gate.]
        if (cdtAmount == 0) revert ZeroAmount();
        _requireValidCollateralAsset(asset);
        if (config.cdp_contract == address(0)) revert NotCdp();
        // [/STEP 1]

        // [STEP 2: rate-assurance pre-snapshot on the touched tranche.
        //          WHY: even though the operation preserves the per-share
        //          rate (we burn shares + stake proportionally), we still
        //          go through the standard snapshot/assert harness so any
        //          future change keeps the invariant under check.]
        TrancheState storage ts = trancheStates[asset][junior];
        _snapshotRateAssurance(asset, junior, ts);
        // [/STEP 2]

        // [STEP 3: convert CDT amount to a share burn. We DO NOT exit to
        //          CDT via `exitVault` because that would route through the
        //          intent gate (junior exits + senior-during-onboarding are
        //          gated by `intentBudget`) — Rust's repay path is explicitly
        //          exempt from those user-side intent gates (it's a debt-
        //          repayment, not a withdrawal). Compute the share count
        //          that maps to `cdtAmount` of stake at the current rate.
        //          We round shares UP (`ceildiv`) so the user is debited at
        //          least `cdtAmount` worth of stake; this is the conservative
        //          direction and keeps rate-assurance happy.]
        if (ts.total_staked == 0 || ts.vault_token_supply == 0) {
            revert RepayExceedsUserStake(cdtAmount, 0);
        }
        // Senior side: materialize pending epoch snapshots BEFORE reducing
        // the user's senior shares (audit T-3 invariant).
        if (!junior) {
            _materializeSeniorSnapshots(msg.sender, asset);
        }
        // shares = ceil(cdtAmount / rho_net) via the tithe ledger (rho =
        // (T + D)/S net of the caller's tithe debt); unwired ledger =>
        // legacy ceil at the gross rate, bit-identical.
        uint256 sharesToBurn;
        uint256 userBal = userTranches[msg.sender][asset][junior];
        bool skipAward;
        {
            address led = sacrificeLedger;
            if (led != address(0)) {
                (, uint256 vtB, uint256 net, uint256 fl, bool wasSac) = ISacrificeLedger(led)
                    .onDrawShares(msg.sender, asset, junior, cdtAmount, ts.total_staked, ts.vault_token_supply);
                _flushPoints(msg.sender, fl);
                if (cdtAmount > net) revert RepayExceedsUserStake(cdtAmount, net);
                sharesToBurn = vtB;
                skipAward = wasSac;
            } else {
                sharesToBurn = (cdtAmount * ts.vault_token_supply + ts.total_staked - 1) / ts.total_staked;
            }
        }
        if (sharesToBurn > userBal) {
            // Surface the user-equivalent CDT for clearer error UX.
            uint256 available = (userBal * ts.total_staked) / ts.vault_token_supply;
            revert RepayExceedsUserStake(cdtAmount, available);
        }
        userTranches[msg.sender][asset][junior] = userBal - sharesToBurn;
        _clampExitRight(msg.sender, asset, junior, userBal - sharesToBurn);
        ts.vault_token_supply -= sharesToBurn;
        // Burn exactly `cdtAmount` of stake (not the share-back-converted
        // amount) so the rate is at least preserved. Any rounding remainder
        // is left on the supply side, which is favourable to the rate.
        ts.total_staked -= cdtAmount;
        totalTrancheStaked -= cdtAmount;

        // Realize appreciation on the repaid shares as POINTS (basis prorated
        // out; best-effort award, never bricks the repay). `cdtAmount` is the
        // stake value given up.
        _realizeAppreciation(msg.sender, asset, junior, sharesToBurn, userBal, cdtAmount, skipAward);
        // [/STEP 3]

        // [STEP 4: T-10 — reset seniorJoinedAtEpoch on full senior exit so a
        //          re-entry post-haircut gets a fresh post-haircut join-epoch.]
        if (!junior && userTranches[msg.sender][asset][false] == 0) {
            delete seniorJoinedAtEpoch[asset][msg.sender];
        }
        // [/STEP 4]

        // [STEP 5: T-13 — keep `userPrincipalBase` in sync with active stake.]
        {
            uint256 base = userPrincipalBase[msg.sender];
            if (cdtAmount > base) userPrincipalBase[msg.sender] = 0;
            else userPrincipalBase[msg.sender] = base - cdtAmount;
        }
        // [/STEP 5]

        // [STEP 6: approve CDP for the CDT and route the repay. Translation
        //          Rule 4 — Rust's CDP-Wasm reply chain becomes a direct
        //          interface call. The CDP's `repay` pulls CDT via
        //          `safeTransferFrom(msg.sender == this, ...)`, so we set
        //          a forceApprove right before the call. We snapshot the
        //          pre-call CDT balance so we can detect + forward any
        //          excess refund (M-6 over-payment branch inside CDP.repay).]
        // [C6-family fix] The third CDT outflow sized against the pool balance,
        // and the last one still escrow-blind. STEP 3 above burned this user's
        // shares UNCONDITIONALLY; the `forceApprove` below then authorises the
        // CDP to pull `cdtAmount` of POOL CDT. Nothing netted
        // `seniorRefillEscrow`, so a permissionless repay could push
        // `cdt.balanceOf(this)` BELOW the escrow — unbacking it and bricking
        // `claimRefill` for senior claimants who have already taken a haircut.
        // Same harm as C6, reached through a function neither the C6 fix, the
        // `exitVault` fix, nor the `drawForLiquidation` fix covers.
        //
        // REVERT, unlike `drawForLiquidation`, which clamps. That function has
        // a return channel the queue reads (`filled += got`) and a caller that
        // must not be bricked mid-walk. This one returns nothing, is called
        // DIRECTLY by the position owner, and has already burned shares against
        // a fixed `cdtAmount` — a silent partial repay would leave the user
        // debited for debt that was never retired. Same reasoning as
        // `ExitPayoutShortfall`; the user simply retries with less.
        //
        // Bound on `cdtAmount` (the allowance ceiling) rather than on what the
        // CDP actually pulls: the approval is what authorises CDT to leave, and
        // the pull happens inside an external call we cannot pre-measure.
        // Conservative in the safe direction.
        {
            uint256 cdtBalNow = cdt.balanceOf(address(this));
            uint256 reservedNow = seniorRefillEscrow;
            uint256 cdtFreeNow = cdtBalNow > reservedNow ? cdtBalNow - reservedNow : 0;
            if (cdtFreeNow < cdtAmount) revert RepayExceedsFreeCdt(cdtAmount, cdtFreeNow);
        }

        uint256 cdtPre = cdt.balanceOf(address(this));
        IERC20(address(cdt)).forceApprove(config.cdp_contract, cdtAmount);
        ICdpRepay(config.cdp_contract).repay(positionId, msg.sender, cdtAmount, asset);
        // Clear leftover allowance defensively (CDP may have pulled less than
        // requested if the position's debt was smaller — the surplus came
        // back to us in `cdtPre + (cdtAmount - actualPulled)`).
        IERC20(address(cdt)).forceApprove(config.cdp_contract, 0);
        uint256 cdtPost = cdt.balanceOf(address(this));
        // [/STEP 6]

        // [STEP 7: forward any CDP-refund back to the user. Without this the
        //          Transmuter would silently retain CDT that belongs to the
        //          payer — matches Rust's BankMsg::Send refund branch at
        //          contract.rs:1213-1219.]
        uint256 spent = cdtPre >= cdtPost ? cdtPre - cdtPost : 0; // amount actually consumed
        if (spent < cdtAmount) {
            uint256 refund = cdtAmount - spent;
            // CDP refunds excess to msg.sender (this). Forward to user.
            Tokenfactory.send(cdt, msg.sender, refund);
        }
        // [/STEP 7]

        emit UserDebtRepaid(positionId, msg.sender, asset, junior, sharesToBurn, cdtAmount);

        // [STEP 8: rate-assurance post-condition. The rate is non-decreasing:
        //          we burned `sharesToBurn` shares (rounded UP) and only
        //          `cdtAmount` stake (which is `<= sharesToBurn * rate_pre`),
        //          so post_rate >= pre_rate by construction.]
        _assertRateNonDecreasing(asset, junior);
        // [/STEP 8]
    }

    // =================================================================
    // TransferDepositOwnership — Rust:1224-1293 (audit P-6)
    // =================================================================

    /// @notice REMEDIATION (P-6): port `transfer_deposit_ownership`. Reassigns
    ///         `vtAmount` of vault tokens from `fromUser` to `toUser` for the
    ///         given (asset, junior) tranche without unwinding.
    ///
    /// Rust ref: /Users/EBmic/membrane-core/contracts/transmuter/src/contract.rs:1224-1293
    ///   `execute_transfer_deposit_ownership`. Rust's version was designed
    ///   for the acquisition-routed flow (`from = acquisition_contract`,
    ///   bank-send to new_owner). The Solidity port generalises the surface
    ///   to a peer-to-peer share transfer because acquisition deposits are
    ///   already onto user-owned tranches in this port (see
    ///   `enterVault.isAcquisitionPath`); the migration UX the bug
    ///   description references is "transfer my vault tokens" which is
    ///   exactly this signature.
    ///
    /// AUTH: `msg.sender == fromUser` matches Rust:1156 (`info.sender ==
    ///       user_info.position_owner` semantics).
    ///
    /// EPOCH PRESERVATION (CRITICAL): the receiver inherits the SENDER's
    /// `seniorJoinedAtEpoch[asset]` value. Setting it to `currentEpoch+1`
    /// (the default in `enterVault`) would let users dodge the
    /// BAD_DEBT_WATERFALL.md §5.3 senior-haircut "new entrant exclusion"
    /// by laundering shares through a transfer. We pessimistically keep
    /// the OLDEST of the two parties' join-epochs so the receiver is
    /// liable for any open haircut claim that already touched the sender.
    /// If the receiver had no prior senior position, they inherit the
    /// sender's value verbatim.
    ///
    /// @param fromUser  Source user; must equal msg.sender.
    /// @param toUser    Destination user; must not be the zero address.
    /// @param asset     Tranche asset.
    /// @param junior    true ⇒ junior side, false ⇒ senior side.
    /// @param vtAmount  Vault token (share) count to move.
    function transferDepositOwnership(address fromUser, address toUser, bytes32 asset, bool junior, uint256 vtAmount)
        external
        nonReentrant
    {
        // [STEP 1: auth + input validation.]
        if (msg.sender != fromUser) revert NotDepositOwner();
        if (toUser == address(0)) revert NotDepositOwner();
        if (vtAmount == 0) revert ZeroAmount();
        _requireValidCollateralAsset(asset);
        // [/STEP 1]

        // [STEP 2: snapshot rate so we can assert the operation does not
        //          mutate the per-share rate. WHY: a pure share transfer is
        //          rate-preserving by construction (supply unchanged,
        //          stake unchanged); we route through the standard harness
        //          to lock-in that invariant against future drift.]
        TrancheState storage ts = trancheStates[asset][junior];
        _snapshotRateAssurance(asset, junior, ts);
        // [/STEP 2]

        // [STEP 3: senior side — materialize BOTH parties' pending epoch
        //          snapshots BEFORE moving shares (audit T-3). Without this,
        //          a user could escape a pending haircut by transferring to
        //          a fresh address whose snapshot has not been taken yet.]
        if (!junior) {
            _materializeSeniorSnapshots(fromUser, asset);
            _materializeSeniorSnapshots(toUser, asset);
        }
        // [/STEP 3]

        // [STEP 4: balance check + transfer.]
        // Tithe-ledger touch for BOTH parties: pending tithes materialize,
        // points flush, and the sender's debt moves PRO-RATA with the
        // shares (receiver inherits -- spec section 8; conservation and rho
        // untouched). No burns exist, so requests sized to the raw balance
        // are always valid (the settlement-era clamp is retired).
        {
            address led = sacrificeLedger;
            if (led != address(0)) {
                (uint256 flF, uint256 flT) = ISacrificeLedger(led).onTransfer(fromUser, toUser, asset, junior, vtAmount);
                _flushPoints(fromUser, flF);
                _flushPoints(toUser, flT);
            }
        }
        uint256 fromBal = userTranches[fromUser][asset][junior];
        if (vtAmount > fromBal) revert InsufficientShares(vtAmount, fromBal);
        userTranches[fromUser][asset][junior] = fromBal - vtAmount;
        // R25: the shares left `fromUser`, so its exit right no longer covers
        // them. `toUser` gains shares and NO right: a right is not transferable.
        _clampExitRight(fromUser, asset, junior, fromBal - vtAmount);
        userTranches[toUser][asset][junior] += vtAmount;
        // Authoritative mirror sync (post-touch, anchors fresh).
        if (sacrificeLedger != address(0)) {
            ISacrificeLedger(sacrificeLedger).onVtSet(fromUser, asset, junior, userTranches[fromUser][asset][junior]);
            ISacrificeLedger(sacrificeLedger).onVtSet(toUser, asset, junior, userTranches[toUser][asset][junior]);
        }
        // Cost basis follows the transferred shares (proportional, floor) so
        // realized appreciation stays conserved across the ownership move —
        // no realization here (a transfer is not an exit). POINTS ONLY.
        {
            uint256 basisMoved = fromBal == 0 ? 0 : (costBasis[fromUser][asset][junior] * vtAmount) / fromBal;
            costBasis[fromUser][asset][junior] -= basisMoved;
            costBasis[toUser][asset][junior] += basisMoved;
        }
        // [/STEP 4]

        // Note: cdtSideTotal and pairedSideTotal are not changed — ownership transfer
        // is not a net deposit or withdrawal. Vault tokens implicitly carry their
        // contract-wide proportional claim on CDT/paired, so no per-user tracking needed.

        // [STEP 5: epoch inheritance for the senior side (BAD_DEBT_WATERFALL
        //          §5.3 new-entrant exclusion preservation).]
        if (!junior) {
            uint256 senderJoin = seniorJoinedAtEpoch[asset][fromUser];
            uint256 receiverJoin = seniorJoinedAtEpoch[asset][toUser];

            if (receiverJoin == 0) {
                // Receiver had no senior position; inherit sender's epoch
                // verbatim. This is the load-bearing line: the bug is the
                // receiver getting `currentEpoch+1` (a future-fresh stamp)
                // which would skip every already-recorded haircut.
                seniorJoinedAtEpoch[asset][toUser] = senderJoin;
            } else if (senderJoin != 0 && senderJoin < receiverJoin) {
                // Receiver already had a senior position with a LATER join
                // epoch than the sender. Pessimistically keep the older
                // (sender's) epoch so the receiver is on the hook for any
                // older still-open claim. (Matches the principle that a
                // transfer cannot reduce a user's haircut surface.)
                seniorJoinedAtEpoch[asset][toUser] = senderJoin;
            }

            // If the sender is now fully exited from senior, clear their stamp
            // (mirrors `exitVault` T-10 behaviour) so a future re-entry is
            // post-haircut.
            if (userTranches[fromUser][asset][false] == 0) {
                delete seniorJoinedAtEpoch[asset][fromUser];
            }
        }
        // [/STEP 5]

        emit DepositOwnershipTransferred(fromUser, toUser, asset, junior, vtAmount);

        // [STEP 6: rate-assurance — exactly-equal pre/post for the transfer
        //          itself (only user-share balances moved); the sacrifice
        //          settlement above may have RAISED the rate, which the
        //          non-decreasing check admits.]
        _assertRateNonDecreasing(asset, junior);
        // [/STEP 6]
    }

    // =================================================================
    // RequestTrancheUpdate — R40 fix: an intent-gated move BY VALUE
    // =================================================================

    /// @notice File a move of `vt` of the caller's `(fromAsset, fromJunior)`
    ///         shares into `(toAsset, toJunior)`. The move is a
    ///         `TrancheMove` switching intent: it waits `switching_period`
    ///         (>= MIN_SWITCHING_PERIOD_S, the same delay as a junior exit)
    ///         and only the caller can apply it, with `executeSwitch`, inside
    ///         the execution window. Returns the intent id.
    /// @dev    R40 FIX (board 2026-10-12; owner rulings 2026-10-13: every
    ///         tranche or slot move waits the unstaking period, in either
    ///         direction; safety over liveness). The legacy function moved
    ///         shares BY COUNT with no stake and no gate. Into an empty or
    ///         wiped senior tranche the rate check returned early, and the
    ///         next senior deposit minted 1:1 into the planted supply (PoC:
    ///         1 CDT took 998 CDT of a 1,000 CDT deposit). The move now
    ///         applies at execution as exit + enter BY VALUE (`_applyTrancheMove`),
    ///         so `total_staked` moves with the shares and no other holder's
    ///         claim changes. One leg per intent; file several for a split.
    ///
    ///         PORT DIVERGENCE (recorded in 03-KNOWN-BY-DESIGN.md): the Quint
    ///         `RequestTrancheUpdate` (transmuter.qnt:953) is an instant,
    ///         by-count, multi-leg reshuffle. That spec action IS the R40
    ///         defect. Rust `new-age-cdp` has no tranche move at all; there a
    ///         move is ExitVault + EnterVault by value, which this mirrors.
    function requestTrancheUpdate(
        bytes32 fromAsset,
        bool fromJunior,
        bytes32 toAsset,
        bool toJunior,
        uint256 vt
    ) external nonReentrant returns (uint256 id) {
        if (vt == 0) revert ZeroAmount();
        if (fromAsset == toAsset && fromJunior == toJunior) revert WindowMalformed();
        // P-20 + onboarding lock at request (AUTONOMOUS_COLLATERAL §2:
        // `requestTrancheUpdate(a, *)` reverts in the window); re-run at apply.
        _moveGates(fromAsset, toAsset);
        // Hygiene (R25 shape): file only against shares the caller holds now.
        // `executeSwitch` re-checks the balance when the move applies.
        uint256 bal = userTranches[msg.sender][fromAsset][fromJunior];
        if (vt > bal) revert InsufficientShares(vt, bal);
        id = _fileIntent(
            IntentKind.TrancheMove, abi.encode(fromAsset, fromJunior, toAsset, toJunior, vt)
        );
    }

    /// @dev The per-asset gates the legacy reshuffle applied to every leg: the
    ///      P-20 registered-collateral check and the onboarding withdraw lock.
    function _moveGates(bytes32 fa, bytes32 ta) internal view {
        _requireValidCollateralAsset(fa);
        _requireWithdrawAllowed(fa);
        _requireValidCollateralAsset(ta);
        _requireWithdrawAllowed(ta);
    }

    /// @notice Apply an executed `TrancheMove` intent: burn the source shares
    ///         at the source exit price, then mint that value into the target
    ///         at the target price. Value-neutral for every other holder (I1).
    /// @dev    Same per-asset gates the legacy reshuffle applied, re-checked
    ///         at execution. The source leg is `_burnShares` (the exit
    ///         price, tithe debt settled like an exit, appreciation realized
    ///         as points, T-10 join-epoch reset). The target leg is
    ///         `_creditTranche` (the enterVault mint: refuses a wiped tranche
    ///         and a zero-share mint, pins pre-mint refill snapshots, stamps
    ///         the senior join epoch). `totalTrancheStaked`, principal base and
    ///         the LP-composition tallies are net unchanged, so neither leg
    ///         touches them beyond the stake debit/credit pair.
    function _applyTrancheMove(address user, bytes memory data) internal {
        (bytes32 fa, bool fj, bytes32 ta, bool tj, uint256 vt) =
            abi.decode(data, (bytes32, bool, bytes32, bool, uint256));
        _moveGates(fa, ta);

        _snapshotRateAssurance(fa, fj, trancheStates[fa][fj]);
        uint256 value = _burnShares(user, fa, fj, vt);
        // A worthless (wiped) source has nothing to move; exit it instead.
        if (value == 0) revert ZeroAmount();
        _assertRateNonDecreasing(fa, fj);

        _creditTranche(user, ta, tj, value);
        emit TrancheMoved(user, fa, fj, ta, tj, vt, value);
    }

    // =================================================================
    // Switching-intent flow — Quint:1060-1278
    // =================================================================

    /// @notice Open an exit request (`JuniorExit` or `SeniorOnboardingExit`).
    ///         The caller is recorded as the user.
    /// @dev    Audit T-4 / P-2: the payload's vt_amount is load-bearing.
    ///         `executeSwitch` turns the request into a budget that
    ///         `exitVault` consumes per entry.
    ///         R25: at most one live right per seat, for at most the caller's
    ///         balance, and the budget dies at the request's `expire_time`.
    ///         See `ExitRight`.
    function requestSwitch(IntentKind kind, bytes calldata data) external nonReentrant returns (uint256 id) {
        // R40: a move is filed only through `requestTrancheUpdate`, which
        // validates it. A raw TrancheMove payload is refused here.
        // R25: `JuniorToSenior` and `RemoveAsset` are refused too. Nothing
        // ever read the budget they credited, so they were dead kinds that
        // banked an unbounded number for ever.
        if (kind != IntentKind.JuniorExit && kind != IntentKind.SeniorOnboardingExit) revert UnknownIntentKind();

        (bytes32 asset, uint256 vt, bool side) = _decodeIntentPayload(kind, data);
        if (vt == 0) revert ZeroAmount();
        // [R25 rule 3: file only against shares the caller holds now.]
        uint256 bal = userTranches[msg.sender][asset][side];
        if (vt > bal || vt > type(uint128).max) revert InsufficientShares(vt, bal);

        // [R25 rule 1: one live right per seat.]
        ExitRight storage r = exitRights[msg.sender][asset][side];
        uint64 pending = r.intentId;
        if (pending != 0) {
            SwitchingIntent storage old = switchingIntents[pending];
            if (old.user != address(0)) {
                if (uint64(block.timestamp) <= old.expire_time) revert ExitRightAlreadyLive(asset, side);
                // Expired and never pruned: retire it so it cannot execute later.
                delete switchingIntents[pending];
                delete userIntentIndex[msg.sender][pending];
            }
        }
        if (r.expireTime != 0) {
            if (
                uint64(block.timestamp) <= r.expireTime && intentBudget[msg.sender][uint8(kind)][asset][side] != 0
            ) revert ExitRightAlreadyLive(asset, side);
            intentBudget[msg.sender][uint8(kind)][asset][side] = 0; // dead budget
        }

        id = _fileIntent(kind, data);
        r.cap = uint128(vt);
        r.expireTime = 0;
        r.intentId = uint64(id);
    }

    /// @dev Store a switching intent for `msg.sender` that unlocks after
    ///      `switching_period` and expires `switching_execution_window` later.
    function _fileIntent(IntentKind kind, bytes memory data) internal returns (uint256 id) {
        id = nextIntentId++;
        uint64 nowTs = uint64(block.timestamp);
        uint64 unlock = nowTs + config.switching_period;
        uint64 expire = unlock + config.switching_execution_window;

        switchingIntents[id] = SwitchingIntent({
            id: id,
            user: msg.sender,
            kind: kind,
            data: data,
            created_at: nowTs,
            unlock_time: unlock,
            expire_time: expire
        });
        userIntentIndex[msg.sender][id] = true;

        emit SwitchRequested(id, msg.sender, kind, unlock);
    }

    /// @notice Execute a ready intent. Sets `intentBudget` so a
    ///         subsequent `exitVault` (or matched action) can consume it
    ///         until the intent's `expire_time` (R25).
    ///         A `TrancheMove` intent instead applies the move now, and only
    ///         its owner may execute it (R40 fix).
    /// @dev    Audit T-4 / P-2 fix.
    function executeSwitch(uint256 id) external nonReentrant {
        SwitchingIntent memory i = switchingIntents[id];
        if (i.user == address(0)) revert IntentNotFound();
        uint64 nowTs = uint64(block.timestamp);
        if (nowTs < i.unlock_time) revert IntentNotReady();
        if (nowTs > i.expire_time) revert IntentExpired();

        // [STEP 1: consume the intent so it cannot be replayed.]
        delete switchingIntents[id];
        delete userIntentIndex[i.user][id];
        // [/STEP 1]

        if (i.kind == IntentKind.TrancheMove) {
            // [STEP 2a (R40): a move applies HERE, after the full wait, and
            //          only its owner picks the moment — the value moves now,
            //          as it does at `exitVault` for an exit intent.]
            if (msg.sender != i.user) revert NotIntentOwner();
            _applyTrancheMove(i.user, i.data);
        } else {
            // [STEP 2b: decode payload by kind and credit the budget.
            //          The budget key is keyed (kind, asset, junior). For
            //          `JuniorToSenior`: source side is junior (we charge that
            //          side on exit). For `JuniorExit`: junior=true. For
            //          `SeniorOnboardingExit` and `RemoveAsset`: junior=false.]
            // R25: the budget is SET to what the right still covers (the
            //      amount requested, lowered by every fall of the balance
            //      since), and it dies at this request's `expire_time`.
            (bytes32 asset,, bool side) = _decodeIntentPayload(i.kind, i.data);
            ExitRight storage r = exitRights[i.user][asset][side];
            uint256 granted;
            if (r.intentId == id) {
                granted = r.cap;
                r.cap = 0;
                r.intentId = 0;
                r.expireTime = i.expire_time;
            }
            intentBudget[i.user][uint8(i.kind)][asset][side] = granted;
        }

        emit SwitchExecuted(id, i.user, i.kind);
    }

    function cancelSwitch(uint256 id) external nonReentrant {
        SwitchingIntent memory i = switchingIntents[id];
        if (i.user == address(0)) revert IntentNotFound();
        if (i.user != msg.sender) revert NotIntentOwner();
        delete switchingIntents[id];
        delete userIntentIndex[i.user][id];
        _clearPendingExitRight(i, id);
        emit SwitchCancelled(id, i.user);
    }

    /// @dev R25 — a cancelled or pruned exit request frees its seat.
    function _clearPendingExitRight(SwitchingIntent memory i, uint256 id) internal {
        if (i.kind != IntentKind.JuniorExit && i.kind != IntentKind.SeniorOnboardingExit) return;
        (bytes32 asset,, bool side) = _decodeIntentPayload(i.kind, i.data);
        ExitRight storage r = exitRights[i.user][asset][side];
        if (r.intentId == id) {
            r.cap = 0;
            r.intentId = 0;
        }
    }

    /// @dev R25 rule 3 — called at EVERY site that lowers
    ///      `userTranches[user][asset][junior]`, with the new balance. A right
    ///      never covers more than the holder has held without a break since
    ///      the request. One SLOAD when the seat has no right.
    function _clampExitRight(address user, bytes32 asset, bool junior, uint256 newBal) internal {
        ExitRight storage r = exitRights[user][asset][junior];
        uint64 expireTime = r.expireTime;
        if (r.intentId == 0 && expireTime == 0) return;
        if (r.cap > newBal) r.cap = uint128(newBal);
        if (expireTime != 0) {
            uint8 k = uint8(junior ? IntentKind.JuniorExit : IntentKind.SeniorOnboardingExit);
            if (intentBudget[user][k][asset][junior] > newBal) intentBudget[user][k][asset][junior] = newBal;
        }
    }

    /// @notice Permissionless prune of an expired intent.
    /// @dev    Audit T-11 fix: idempotent — early-return on missing intent
    ///         rather than revert, so a race with `executeSwitch` does not
    ///         revert the loser. We still revert on "not-yet-expired" to
    ///         distinguish prune from cancel.
    function pruneExpiredIntent(uint256 id) external nonReentrant {
        SwitchingIntent memory i = switchingIntents[id];
        if (i.user == address(0)) return; // idempotent missing
        if (uint64(block.timestamp) <= i.expire_time) revert IntentNotReady();
        delete switchingIntents[id];
        delete userIntentIndex[i.user][id];
        _clearPendingExitRight(i, id);
    }

    // =================================================================
    // Owner / governance admin
    // =================================================================

    /// @notice Owner-only operational config update.
    function updateOperationalConfig(
        uint256 newUsageFee,
        uint256 newAffiliateFee,
        bool newSendSwapFee,
        uint256 newRevDistPct,
        uint256 newMaxMgtFee,
        uint64 newSwitchingPeriod,
        uint64 newSwitchingExecWindow
    ) external onlyOwner nonReentrant {
        if (newUsageFee > MembraneConstants.MAX_USAGE_FEE) revert UsageFeeAboveCap();
        if (newAffiliateFee > MembraneConstants.MAX_AFFILIATE_FEE) revert AffiliateFeeAboveCap();
        if (newRevDistPct > MembraneConstants.MAX_REVDIST_PERCENTAGE) revert RevDistPctAboveCap();
        if (newMaxMgtFee > MembraneConstants.MAX_MAX_MGT_FEE) revert MaxMgtFeeAboveCap();
        if (newSwitchingPeriod < MembraneConstants.MIN_SWITCHING_PERIOD_S) revert SwitchingPeriodBelowFloor();

        config.usage_fee = newUsageFee;
        config.affiliate_fee = newAffiliateFee;
        config.send_swap_fee = newSendSwapFee;
        config.revenue_distributor_fee_percentage = newRevDistPct;
        config.max_management_fee = newMaxMgtFee;
        config.switching_period = newSwitchingPeriod;
        config.switching_execution_window = newSwitchingExecWindow;
        emit ConfigUpdated();
    }

    /// @notice Owner-only: set the P-19 composition target + leeway.
    ///         `compositionLeeway == 0` disables the deposit-alignment gate.
    /// @dev    Operational-class param (same tier as `usage_fee` in
    ///         `updateOperationalConfig`, not Cat-A): worst-case abuse is
    ///         deposit griefing (blocking entries), never extraction —
    ///         swaps/exits are unaffected by these fields.
    function setCompositionTarget(uint256 newTargetRatio, uint256 newLeeway) external onlyOwner {
        if (newTargetRatio > MembraneConstants.DECIMAL_FRACTIONAL) revert RatioAboveOne();
        if (newLeeway > MembraneConstants.DECIMAL_FRACTIONAL) revert RatioAboveOne();
        cdtTargetRatio = newTargetRatio;
        compositionLeeway = newLeeway;
        emit CompositionTargetUpdated(newTargetRatio, newLeeway);
    }

    /// @notice Owner-callable: set/unset an allowlisted swap caller.
    function setSwapAllowlisted(address who, bool allowed) external onlyOwner {
        swapAllowlist[who] = allowed;
        emit SwapAllowlistUpdated(who, allowed);
    }

    /// @notice Owner-callable: set/unset a deployment-venue marker. Used to
    ///         track paired-asset outflow to vetted venues.
    function setDeploymentVenue(address venue, bool isVenue) external onlyOwner {
        deploymentVenue[venue] = isVenue;
        emit DeploymentVenueUpdated(venue, isVenue);
    }

    /// @notice One-shot cross-organ wiring (Phase O Stream 3.A). Owner-only,
    ///         callable exactly once. Replaces the legacy `setLtvDiscoStream1`.
    /// @dev    OPTIONAL: `ltvDiscoStream1_` may be zero — Transmuter then
    ///         skips the Stream-1 bootstrap-flip notifications.
    function initialize(address ltvDiscoStream1_, address capController_) external onlyOwner {
        if (_initialized) revert AlreadyInitialized();

        ltvDiscoStream1 = ltvDiscoStream1_;

        if (capController_ != address(0)) {
            capController = ICapController(capController_);
            emit CapControllerSet(capController_);
        }

        _initialized = true;
        emit Initialized(msg.sender);
    }

    /// @notice Set an affiliate. The affiliate cap is enforced (Rust state.rs:45).
    /// @dev    Rust:1297-1340.
    function setAffiliate(address affiliate) external nonReentrant {
        if (affiliate == address(0)) revert ZeroAddress();
        _addAffiliateFromDeposit(msg.sender, affiliate, config.affiliate_fee);
    }

    /// @notice Append a daily conversion-rate snapshot to `rateHistory`.
    ///         Rate-limited to once per day.
    /// @dev    Rust:1109-1144. PORT NOTE: Rust queries CDP for
    ///         `total_deposit_value`; we use `totalTrancheStaked` as the
    ///         denominator, with `cdt + paired balance` (less escrow) as
    ///         the numerator — matches Rust's intent (off-chain analytics
    ///         only).
    function addToRateHistory() external nonReentrant {
        uint64 nowTs = uint64(block.timestamp);
        uint256 secondsSince = nowTs - lastRateUpdate;
        if (secondsSince < RATE_HISTORY_MIN_INTERVAL_S) revert RateHistoryTooSoon(secondsSince);

        uint256 denom = totalTrancheStaked;
        uint256 num;
        // Numerator = total deposit value held by the contract.
        uint256 cdtBal = cdt.balanceOf(address(this));
        cdtBal = cdtBal > seniorRefillEscrow ? cdtBal - seniorRefillEscrow : 0;
        uint256 pairedBal = address(pairedAsset) == address(0) ? 0 : _pairedToCanonical(_freePairedBalance());
        num = cdtBal + pairedBal;

        uint256 conversionRate;
        if (denom == 0) {
            conversionRate = 1e12; // 1.0 scaled by 1e12, matches Rust:1127.
        } else {
            // (num / denom) scaled to 1e12.
            conversionRate = (num * 1e12) / denom;
        }

        _appendRateHistory(RateHistoryEntry({timestamp: nowTs, conversion_rate: conversionRate}));
        lastRateUpdate = nowTs;
        emit RateHistoryAppended(nowTs, conversionRate);
    }

    /// @notice Vault aggregates consumed by Acquisition's dynamic bump-rate
    ///         cap gate. Mirrors the two fields of Rust `VaultInfo` that the
    ///         acquisition crank reads: `total_deposit_value` and
    ///         `paired_asset_balance`. Both values are canonical 18-decimal
    ///         value units, so utilization is dimensionally consistent.
    /// @dev    `totalDepositValue` uses `totalTrancheStaked` (the same
    ///         stand-in `addToRateHistory` uses for `total_deposit_value`).
    function vaultInfoForAcquisition() external view returns (uint256 totalDepositValue, uint256 pairedAssetBalance) {
        totalDepositValue = totalTrancheStaked;
        pairedAssetBalance = address(pairedAsset) == address(0) ? 0 : _pairedToCanonical(_freePairedBalance());
    }

    /// @notice Permissionless: roll the current volume window into history
    ///         and start a fresh window.
    function updateVolumeWindow() external nonReentrant {
        _appendVolumeHistory(volumeWindow);
        volumeWindow = VolumeWindow({
            cdt_swapped: 0,
            cdt_received: 0,
            paired_asset_swapped: 0,
            paired_asset_received: 0,
            block_time: uint64(block.timestamp),
            cumulative_volume: cumulativeVolume
        });
        emit VolumeWindowRolled(uint64(block.timestamp), cumulativeVolume);
    }

    /// @inheritdoc MembraneAccessControl
    function _applyConfigChange(bytes32 fieldId, bytes memory newValue) internal override {
        if (fieldId == bytes32("transmuter.cdp")) {
            address v = abi.decode(newValue, (address));
            if (v == address(0)) revert ZeroAddress();
            config.cdp_contract = v;
        } else if (fieldId == bytes32("transmuter.acquisition")) {
            address v = abi.decode(newValue, (address));
            config.acquisition_contract = v;
        } else if (fieldId == bytes32("transmuter.collateral")) {
            address v = abi.decode(newValue, (address));
            config.collateral_contract = v;
        } else if (fieldId == bytes32("transmuter.revdist")) {
            address v = abi.decode(newValue, (address));
            config.revenue_distributor = v;
        } else if (fieldId == bytes32("transmuter.cdtdenom")) {
            config.cdt_denom = abi.decode(newValue, (bytes32));
        } else if (fieldId == bytes32("transmuter.paired")) {
            config.paired_asset_denom = abi.decode(newValue, (bytes32));
        } else if (fieldId == bytes32("transmuter.capcontroller")) {
            address v = abi.decode(newValue, (address));
            // Zero address is allowed (disables the cap)
            capController = ICapController(v);
            if (v != address(0)) emit CapControllerSet(v);
        } else {
            revert UnknownConfigField(fieldId);
        }
        emit ConfigUpdated();
    }

    // =================================================================
    // Internal helpers
    // =================================================================

    function _validateConfig(TConfig memory c) internal pure {
        if (c.usage_fee > MembraneConstants.MAX_USAGE_FEE) revert UsageFeeAboveCap();
        if (c.affiliate_fee > MembraneConstants.MAX_AFFILIATE_FEE) revert AffiliateFeeAboveCap();
        if (c.revenue_distributor_fee_percentage > MembraneConstants.MAX_REVDIST_PERCENTAGE) {
            revert RevDistPctAboveCap();
        }
        if (c.max_management_fee > MembraneConstants.MAX_MAX_MGT_FEE) revert MaxMgtFeeAboveCap();
        if (c.switching_period < MembraneConstants.MIN_SWITCHING_PERIOD_S) revert SwitchingPeriodBelowFloor();
    }

    /// @notice P-19: effective CDT target ratio. Floors the configured
    ///         target by `deployedPairedAsset / totalDeposits` — paired
    ///         asset deployed to venues is not on hand, so the on-hand mix
    ///         must carry proportionally more CDT. Mirrors Rust
    ///         `compute_effective_cdt_target_ratio` (contract.rs:1733-1741;
    ///         total_deposits excludes acquisition deposits per
    ///         `get_total_deposit_value`, :1826-1833).
    function _effectiveCdtTargetRatio() internal view returns (uint256) {
        uint256 target = cdtTargetRatio;
        uint256 total = cdt.balanceOf(address(this))
            + (address(pairedAsset) == address(0) ? 0 : _pairedToCanonical(_freePairedBalance()));
        uint256 acq = acquisitionDepositTotalValue;
        total = total > acq ? total - acq : 0;
        if (total == 0) return target;
        uint256 minTarget =
            MembraneMath.mulRatio(_pairedToCanonical(deployedPairedAsset), MembraneConstants.DECIMAL_FRACTIONAL, total);
        if (minTarget > MembraneConstants.DECIMAL_FRACTIONAL) {
            minTarget = MembraneConstants.DECIMAL_FRACTIONAL;
        }
        return minTarget > target ? minTarget : target;
    }

    /// @notice P-19: deposit-alignment gate. A deposit must leave the
    ///         pool's CDT/(CDT+paired) ratio within `compositionLeeway` of
    ///         the effective target, or move it toward the target. Mirrors
    ///         Rust `ensure_deposit_alignment` (contract.rs:1744-1793).
    /// @dev    Called BEFORE the pull (enterVault STEP 4c precedes STEP 5),
    ///         so current balances are the Rust "pre" balances and the
    ///         post-deposit state is computed by addition — no subtraction
    ///         underflow branch needed.
    function _ensureDepositAlignment(uint256 fundsCdt, uint256 fundsPairedCanonical) internal view {
        uint256 target = _effectiveCdtTargetRatio();
        uint256 leeway = compositionLeeway;
        uint256 dFrac = MembraneConstants.DECIMAL_FRACTIONAL;

        uint256 preCdt = cdt.balanceOf(address(this));
        uint256 prePaired = address(pairedAsset) == address(0) ? 0 : _pairedToCanonical(_freePairedBalance());
        uint256 totalBefore = preCdt + prePaired;
        uint256 depositValue = fundsCdt + fundsPairedCanonical; // nonzero per STEP 1

        if (totalBefore == 0) {
            // First value into an empty pool: the deposit's own mix must
            // sit within leeway of target (Rust :1765-1769).
            uint256 depositRatio = (fundsCdt * dFrac) / depositValue;
            if (_absDiff(depositRatio, target) > leeway) {
                revert DepositMisaligned(depositRatio, target, leeway);
            }
            return;
        }

        uint256 currentRatio = (preCdt * dFrac) / totalBefore;
        uint256 newRatio = ((preCdt + fundsCdt) * dFrac) / (totalBefore + depositValue);
        uint256 newDiff = _absDiff(newRatio, target);
        if (newDiff <= leeway) return;
        // Outside leeway: allowed only if not moving further from target
        // (Rust :1781-1791 rejects strictly-worse deposits).
        if (newDiff > _absDiff(currentRatio, target)) {
            revert DepositMisaligned(newRatio, target, leeway);
        }
    }

    function _absDiff(uint256 a, uint256 b) internal pure returns (uint256) {
        return a >= b ? a - b : b - a;
    }

    function _snapshotRateAssurance(bytes32 asset, bool junior, TrancheState storage ts) internal {
        // With the tithe ledger wired, the assured rate is rho = (T + D)/S
        // (docs/SACRIFICE-TITHE-LEDGER.md identity 1: exits/mints leave rho
        // invariant, yield raises it). Unwired => D = 0, legacy T/S.
        trancheRateAssurance[asset][junior] = TrancheRateAssurance({
            pre_vault_token_supply: ts.vault_token_supply, pre_total_staked: ts.total_staked + _dOf(asset, junior)
        });
    }

    /// @notice Per-tranche rate-non-decreasing post-condition.
    /// @dev    Conversion rate := total_staked * SCALE / vault_token_supply.
    ///         Slash paths take the snapshot AFTER the mutation so the post
    ///         IS the pre and the assertion holds vacuously — see T-9.
    function _assertRateNonDecreasing(bytes32 asset, bool junior) internal {
        TrancheState memory ts = trancheStates[asset][junior];
        TrancheRateAssurance memory ra = trancheRateAssurance[asset][junior];

        if (ts.vault_token_supply == 0) {
            delete trancheRateAssurance[asset][junior];
            return;
        }
        if (ra.pre_vault_token_supply == 0) {
            delete trancheRateAssurance[asset][junior];
            return;
        }

        uint256 preRate = (ra.pre_total_staked * MembraneConstants.DECIMAL_FRACTIONAL) / ra.pre_vault_token_supply;
        uint256 postRate =
            ((ts.total_staked + _dOf(asset, junior)) * MembraneConstants.DECIMAL_FRACTIONAL) / ts.vault_token_supply;

        if (postRate < preRate) revert RateAssuranceFailed(asset, junior);

        delete trancheRateAssurance[asset][junior];
    }

    function _advanceOldestEpoch(bytes32 asset, uint256 startedAt) internal {
        uint256 latest = epochId[asset];
        uint256 e = startedAt + 1;
        while (e <= latest && outstandingClaim[e][asset] == 0) {
            e++;
        }
        oldestOpenEpoch[asset] = e > latest ? 0 : e;
    }

    function _requireWithdrawAllowed(bytes32 asset) internal view {
        if (config.collateral_contract != address(0)) {
            ICollateral(config.collateral_contract).requireWithdrawAllowed(asset);
        }
    }

    /// @notice REMEDIATION (P-20): reject `asset` if it is not registered on
    ///         the wired Collateral contract. Called at the head of every
    ///         user-supplied-asset entrypoint (`enterVault`,
    ///         `requestTrancheUpdate`, `addRevenue`, and any tranche-touching
    ///         path on the repay / transfer surface added in P-3 / P-6).
    ///
    /// Rust ref: /Users/EBmic/membrane-core/contracts/transmuter/src/contract.rs:1652-1673
    ///   `validate_collateral_denoms` — queries the Collateral basket and
    ///   confirms each (denom) is one of the registered `collateral_types`.
    ///   The Solidity port collapses that wasm-smart query into a direct
    ///   `ICollateral.isValidCollateral` call (Translation Rule 3).
    ///
    /// WHY: ghost-tranche bug. Without this gate, `enterVault` accepted
    /// arbitrary `bytes32` denoms and minted shares against them; combined
    /// with the unrestricted `addRevenue` (also pre-P-4) a caller could
    /// inflate their bogus tranche's `total_staked` and harvest CDT on
    /// `exitVault`. The cheapest correct fix is to require Collateral
    /// registry membership upfront — the same invariant Rust enforces.
    function _requireValidCollateralAsset(bytes32 asset) internal view {
        // Fail-open when no Collateral contract is wired (single-organ test
        // fixtures, pre-deploy bootstrap). Matches `_requireWithdrawAllowed`
        // semantics so the gate composes correctly across construction
        // sequencing.
        if (config.collateral_contract == address(0)) return;
        if (!ICollateral(config.collateral_contract).isValidCollateral(asset)) {
            revert InvalidCollateralAsset(asset);
        }
    }

    /// @notice Per AUTONOMOUS_COLLATERAL §2 hard lock — withdrawals are
    ///         blocked during the onboarding window.
    function _requireExitPermitted(address, bytes32 asset, bool junior, uint256) internal view {
        if (config.collateral_contract == address(0)) return;
        bool inOnboarding = ICollateral(config.collateral_contract).isAssetInOnboarding(asset);
        if (!junior && !inOnboarding) return; // senior post-onboarding: unblocked
        if (inOnboarding) revert AssetInOnboarding(asset);
        // Junior post-onboarding falls through — intent gate handles it.
    }

    /// @notice Quint `tranche_entry_covered` predicate. Audit T-4 / P-2.
    /// @dev    Junior exits and senior-during-onboarding require a matching
    ///         intent budget. Senior post-onboarding does NOT require an
    ///         intent (handled by the hard onboarding lock in
    ///         `_requireExitPermitted` already).
    function _requireIntentCovered(address user, bytes32 asset, bool junior, uint256 vtAmount) internal {
        if (vtAmount == 0) return; // nothing to gate

        // We branch the kind based on (junior, onboarding) tuple:
        //   junior=true                         → IntentKind.JuniorExit
        //   senior + inOnboarding=true          → IntentKind.SeniorOnboardingExit
        //   senior + inOnboarding=false         → no intent required
        bool inOnboarding;
        if (config.collateral_contract != address(0)) {
            inOnboarding = ICollateral(config.collateral_contract).isAssetInOnboarding(asset);
        }

        IntentKind kind;
        bool side;
        if (junior) {
            kind = IntentKind.JuniorExit;
            side = true;
        } else if (inOnboarding) {
            kind = IntentKind.SeniorOnboardingExit;
            side = false;
        } else {
            // Senior post-onboarding: no intent required; the hard lock has
            // already cleared this path above.
            return;
        }

        uint256 budget = intentBudget[user][uint8(kind)][asset][side];
        // R25 rule 2: an executed budget is spendable only until its
        // request's `expire_time`.
        if (budget < vtAmount || uint64(block.timestamp) > exitRights[user][asset][side].expireTime) {
            revert IntentNotCovered(asset, junior, vtAmount);
        }
        intentBudget[user][uint8(kind)][asset][side] = budget - vtAmount;
    }

    /// @notice Decode the intent payload to (asset, vt_amount, side).
    ///         `side` is the junior-flag for the budget map.
    /// @dev    Aligned with `IntentKind` payload layouts in the enum doc.
    function _decodeIntentPayload(IntentKind kind, bytes memory data)
        internal
        pure
        returns (bytes32 asset, uint256 vtAmount, bool side)
    {
        if (kind == IntentKind.JuniorExit) {
            // payload: (bytes32 asset, uint256 vt_amount, address recipient)
            (asset, vtAmount,) = abi.decode(data, (bytes32, uint256, address));
            side = true;
        } else if (kind == IntentKind.JuniorToSenior) {
            // payload: (bytes32 asset, uint256 vt_amount)
            (asset, vtAmount) = abi.decode(data, (bytes32, uint256));
            // We charge the junior side on exit (the source).
            side = true;
        } else if (kind == IntentKind.SeniorOnboardingExit) {
            (asset, vtAmount,) = abi.decode(data, (bytes32, uint256, address));
            side = false;
        } else if (kind == IntentKind.RemoveAsset) {
            // payload: (bytes32 asset, address recipient). vt_amount is
            // implicit — RemoveAsset covers the entire remaining balance.
            // PORT NOTE: this narrows RemoveAsset's surface vs Quint; we
            // leave vt_amount = 0 and let the caller chunk via the other
            // intent kinds. Future enhancement: encode vt_amount in the
            // payload tuple.
            (asset,) = abi.decode(data, (bytes32, address));
            vtAmount = 0;
            side = false;
        } else {
            revert UnknownIntentKind();
        }
    }

    /// @notice Open a new haircut epoch and record snapshot + initial residual.
    function _openHaircutEpoch(bytes32 asset, uint256 residual, uint256 vts) internal {
        uint256 newEpoch = epochId[asset] + 1;
        epochId[asset] = newEpoch;
        snapshotShares[newEpoch][asset] = vts;
        outstandingClaim[newEpoch][asset] = residual;
        _initialResidualAt[newEpoch][asset] = residual;
        if (oldestOpenEpoch[asset] == 0) {
            oldestOpenEpoch[asset] = newEpoch;
        }
        // Global registry: track this claim + grow the global hole.
        if (residual > 0) {
            totalOutstandingHole += residual;
            _registerOpenClaim(asset, newEpoch);
        }
        emit SeniorHaircutOpened(asset, newEpoch, residual, vts);
    }

    // -----------------------------------------------------------------
    // Global open-claim registry helpers
    // -----------------------------------------------------------------

    /// @notice Append `(asset,epoch)` to the open-claim set (idempotent).
    function _registerOpenClaim(bytes32 asset, uint256 epoch) internal {
        if (_openClaimIndexPlus1[asset][epoch] != 0) return; // already present
        _openClaims.push(OpenClaim({asset: asset, epoch: epoch}));
        _openClaimIndexPlus1[asset][epoch] = _openClaims.length; // index+1
    }

    /// @notice Swap-pop `(asset,epoch)` out of the open-claim set (idempotent).
    function _removeOpenClaim(bytes32 asset, uint256 epoch) internal {
        uint256 idxPlus1 = _openClaimIndexPlus1[asset][epoch];
        if (idxPlus1 == 0) return; // not present
        uint256 idx = idxPlus1 - 1;
        uint256 lastIdx = _openClaims.length - 1;
        if (idx != lastIdx) {
            OpenClaim memory moved = _openClaims[lastIdx];
            _openClaims[idx] = moved;
            _openClaimIndexPlus1[moved.asset][moved.epoch] = idx + 1;
        }
        _openClaims.pop();
        _openClaimIndexPlus1[asset][epoch] = 0;
    }

    /// @notice The open claim with the largest `outstandingClaim` (O(n) scan).
    ///         Returns `outstanding == 0` iff the set is empty.
    function _largestOpenClaim() internal view returns (bytes32 asset, uint256 epoch, uint256 outstanding) {
        uint256 n = _openClaims.length;
        for (uint256 i = 0; i < n; ++i) {
            OpenClaim storage c = _openClaims[i];
            uint256 o = outstandingClaim[c.epoch][c.asset];
            if (o > outstanding) {
                outstanding = o;
                asset = c.asset;
                epoch = c.epoch;
            }
        }
    }

    /// @notice Internal affiliate registration. Capped at AFFILIATE_LIMIT.
    function _addAffiliateFromDeposit(address user, address affiliate, uint256 fee) internal {
        AffiliateRecord[] storage list = affiliates[user];
        // No-op if already registered for this user.
        for (uint256 i = 0; i < list.length; i++) {
            if (list[i].affiliate_address == affiliate) return;
        }
        if (list.length >= AFFILIATE_LIMIT) revert AffiliateLimit();
        list.push(
            AffiliateRecord({
                affiliate_address: affiliate, affiliate_fee: fee, time_affiliated: uint64(block.timestamp)
            })
        );
        emit AffiliateRegistered(user, affiliate, fee);
    }

    /// @notice Route a swap's usage fee per `send_swap_fee` config.
    function _distributeFeeFromSwap(bool cdtIn, uint256 fee) internal {
        if (config.send_swap_fee && config.revenue_distributor != address(0)) {
            // Send the configured `revenue_distributor_fee_percentage` slice
            // to the RevDist. Remainder stays in contract.
            uint256 toSend = (fee * config.revenue_distributor_fee_percentage) / MembraneConstants.DECIMAL_FRACTIONAL;
            if (toSend > 0) {
                // Pay in the denom the fee was charged in.
                IERC20 tok = cdtIn ? cdt : pairedAsset;
                Tokenfactory.send(tok, config.revenue_distributor, toSend);
                if (!cdtIn) _assertPairedRevenueBacked();
                emit SwapFeesRouted(config.revenue_distributor, toSend);
            }
            // Remainder (fee - toSend): if CDT, accumulate undistributed;
            // if paired, hold in pending pot.
            uint256 remainder = fee - toSend;
            if (remainder > 0) {
                if (cdtIn) {
                    undistributedFees += remainder;
                } else {
                    pendingPairedRevenue += remainder;
                }
            }
        } else {
            // send_swap_fee == false → accumulate locally.
            if (cdtIn) {
                undistributedFees += fee;
            } else {
                pendingPairedRevenue += fee;
            }
        }
    }

    function _appendTransmuteSnapshot(bool cdtIn, uint256 offered, uint256 received) internal {
        TransmuteSnapshot memory snap = TransmuteSnapshot({
            offered_asset: cdtIn ? config.cdt_denom : config.paired_asset_denom,
            offered_amount: offered,
            received_asset: cdtIn ? config.paired_asset_denom : config.cdt_denom,
            received_amount: received,
            block_time: uint64(block.timestamp)
        });
        transmuteHistory.push(snap);
        if (transmuteHistory.length > TRANSMUTE_HISTORY_CAP) {
            // Shift one slot — bounded by cap, so O(CAP) amortized.
            // We branch only when overflowing the cap.
            for (uint256 i = 0; i + 1 < transmuteHistory.length; i++) {
                transmuteHistory[i] = transmuteHistory[i + 1];
            }
            transmuteHistory.pop();
        }
    }

    function _appendVolumeHistory(VolumeWindow memory w) internal {
        volumeHistory.push(w);
        if (volumeHistory.length > VOLUME_HISTORY_CAP) {
            for (uint256 i = 0; i + 1 < volumeHistory.length; i++) {
                volumeHistory[i] = volumeHistory[i + 1];
            }
            volumeHistory.pop();
        }
    }

    function _appendRateHistory(RateHistoryEntry memory e) internal {
        rateHistory.push(e);
        if (rateHistory.length > RATE_HISTORY_CAP) {
            for (uint256 i = 0; i + 1 < rateHistory.length; i++) {
                rateHistory[i] = rateHistory[i + 1];
            }
            rateHistory.pop();
        }
    }

    function _applyVolumeUpdate(
        uint256 cdt_swapped,
        uint256 cdt_received,
        uint256 paired_swapped,
        uint256 paired_received
    ) internal {
        VolumeWindow memory w = volumeWindow;
        w.cdt_swapped += cdt_swapped;
        w.cdt_received += cdt_received;
        w.paired_asset_swapped += paired_swapped;
        w.paired_asset_received += paired_received;
        uint256 delta = cdt_swapped + cdt_received + _pairedToCanonical(paired_swapped + paired_received);
        cumulativeVolume += delta;
        w.cumulative_volume = cumulativeVolume;
        volumeWindow = w;
    }

    function _pairedToCanonical(uint256 nativeAmount) internal view returns (uint256) {
        return DecimalNormalizer.toCanonical(nativeAmount, pairedAssetDecimals, Math.Rounding.Floor);
    }

    function _freePairedBalance() internal view returns (uint256) {
        uint256 balance = pairedAsset.balanceOf(address(this));
        uint256 reserved = unallocatedPairedRevenue;
        if (balance < reserved) revert PairedRevenueUnderbacked(reserved, balance);
        return balance - reserved;
    }

    function _assertPairedRevenueBacked() internal view {
        if (address(pairedAsset) == address(0)) {
            uint256 reservedZeroPaired = unallocatedPairedRevenue;
            if (reservedZeroPaired != 0) revert PairedRevenueUnderbacked(reservedZeroPaired, 0);
            return;
        }
        uint256 balance = pairedAsset.balanceOf(address(this));
        uint256 reserved = unallocatedPairedRevenue;
        if (balance < reserved) revert PairedRevenueUnderbacked(reserved, balance);
    }

    function _canonicalToPaired(uint256 canonicalAmount) internal view returns (uint256) {
        return DecimalNormalizer.fromCanonical(canonicalAmount, pairedAssetDecimals, Math.Rounding.Floor);
    }

    /// @dev Select a representable native paired amount whose canonical value
    ///      plus escrow-free CDT equals `stake` exactly. Native dust below one
    ///      canonical atom for >18-decimal assets is never transferred as if it
    ///      were free value.
    function _selectExitPayout(
        uint256 stake,
        uint256 cdtAvailable,
        uint256 pairedAvailableNative,
        WithdrawAs withdrawAs
    ) internal view returns (uint256 cdtOut, uint256 pairedOutNative) {
        uint256 available = cdtAvailable + _pairedToCanonical(pairedAvailableNative);
        if (available < stake) revert ExitPayoutShortfall(stake, available);

        uint256 pairedMinNative = stake > cdtAvailable
            ? DecimalNormalizer.fromCanonical(stake - cdtAvailable, pairedAssetDecimals, Math.Rounding.Ceil)
            : 0;
        uint256 pairedMaxNative =
            DecimalNormalizer.fromCanonical(stake, pairedAssetDecimals, Math.Rounding.Floor);
        uint256 representableBalance = DecimalNormalizer.fromCanonical(
            _pairedToCanonical(pairedAvailableNative), pairedAssetDecimals, Math.Rounding.Floor
        );
        if (pairedMaxNative > representableBalance) pairedMaxNative = representableBalance;
        if (pairedMinNative > pairedMaxNative) {
            revert ExitPayoutNotRepresentable(stake, cdtAvailable, pairedScale);
        }

        if (withdrawAs == WithdrawAs.PROPORTIONAL) {
            uint256 targetCanonical = Math.mulDiv(stake, _pairedToCanonical(pairedAvailableNative), available);
            pairedOutNative =
                DecimalNormalizer.fromCanonical(targetCanonical, pairedAssetDecimals, Math.Rounding.Floor);
            if (pairedOutNative < pairedMinNative) pairedOutNative = pairedMinNative;
            if (pairedOutNative > pairedMaxNative) pairedOutNative = pairedMaxNative;
        } else if (withdrawAs == WithdrawAs.CDT) {
            pairedOutNative = pairedMinNative;
        } else {
            // Preserve PAIRED's denomination preference without forcing a
            // mixed payout when its preferred leg is thin but CDT alone can
            // settle the exit. If neither leg alone covers, use the maximum
            // feasible paired amount and fill the exact remainder with CDT.
            uint256 pairedAvailable = _pairedToCanonical(pairedAvailableNative);
            pairedOutNative = pairedAvailable < stake && cdtAvailable >= stake ? 0 : pairedMaxNative;
        }

        cdtOut = stake - _pairedToCanonical(pairedOutNative);
    }

    // =================================================================
    // View helpers
    // =================================================================

    function transmuteHistoryLength() external view returns (uint256) {
        return transmuteHistory.length;
    }

    function volumeHistoryLength() external view returns (uint256) {
        return volumeHistory.length;
    }

    function rateHistoryLength() external view returns (uint256) {
        return rateHistory.length;
    }

    function affiliatesCount(address user) external view returns (uint256) {
        return affiliates[user].length;
    }
}
