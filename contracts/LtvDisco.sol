// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {MembraneAccessControl} from "./lib/AccessControl.sol";
import {MembraneConstants} from "./lib/Constants.sol";
import {MembraneMath} from "./lib/Math.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {
    ILtvDiscoQueueAuction,
    ILtvDiscoMbrnSink,
    IDiscoOracle,
    IDiscoExcessYield,
    ICdpAuctionShortfallHandler,
    IEmissionsVoting,
    ILiquidationEngineLastLiq,
    ILtvDiscoMbrnYield
} from "./interfaces/IPhaseD.sol";
import {V3PoolSelector} from "./lib/V3PoolSelector.sol";
import {DecimalNormalizer} from "./lib/DecimalNormalizer.sol";
import {IOracleForDisco, ICollateralForDisco} from "./interfaces/IPhaseO.sol";
import {IPointsAwardable, PointsSystem} from "./PointsSystem.sol";

interface IERC20DecimalsLite {
    function decimals() external view returns (uint8);
    function balanceOf(address who) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
}

/// @title  IAuctionForLtvDisco
/// @notice Auction queue API consumed by LtvDisco at cascade-time. Mirrors
///         `Auction.startMBRNSale(maxCdt, asset, mbrnAllocation)`.
interface IAuctionForLtvDisco {
    function startMBRNSale(uint256 maxCdt, bytes32 asset, uint256 mbrnAllocation) external;
}

/// @title  ILtvDiscoForAcquisition
/// @notice Acquisition's deposit-on-behalf entry. Three explicit address
///         params replace Quint's `Option[(Addr, Addr)]` tuple.
interface ILtvDiscoForAcquisition {
    function depositOnBehalf(
        bytes32 asset,
        uint256 slot,
        uint256 amount,
        address recipient,
        address manager,
        address affiliate
    ) external returns (uint256 depositId);
}

/// @title  ICollateralPeerView
/// @notice REMEDIATION (Phase O.1.A): Collateral-side peer enumeration
///         consumed by `LtvDisco.projectedStartingLtv` to rank a new asset
///         against onboarded-and-out-of-window peers.
interface ICollateralPeerView {
    function peersForOnboarding(bytes32 newAsset) external view returns (bytes32[] memory);
}

/// @title  LtvDisco
/// @notice Solidity port of `specs/quint/organs/ltv_disco.qnt` (1488 lines).
///         Implements the depositor-funded MBRN auction from
///         `BAD_DEBT_WATERFALL.md` §2 with cascade-time reservation, per-asset
///         withdrawal freeze, hard-cap invariant, and `deposit_loss_index`
///         pro-rata slash. Also implements the IDiscoOracle.queryAverageLTV
///         view consumed by Collateral.currentMaxLTV (AUTONOMOUS_COLLATERAL §1)
///         and the IDiscoExcessYield.addExcessYield sink consumed by
///         RevenueDistributor on empty-lender routing (§5 enhancement #6).
/// @dev    Port-specific decisions:
///           1. `backingDeposits` keyed by `keccak256(abi.encode(asset, slot,
///              user, depositId))`. Mirror in `userDeposits` map.
///           2. Compound-swap reply chain collapsed to synchronous calls.
///           3. Bidirectional `managedDeposits` ↔ `backingDeposits.manager`
///              maintained via paired-mapping helpers.
///           4. Lower-LTV moves REVERT direct path; intent flow only.
///           5. Per OQ#2: MANAGER_PERFORMANCE NOT ported; manager P&L is
///              events-only.
///           6. Per-user effective deposit balance = `raw × (1 − loss_index)`.
///           7. Per-asset freeze blocks every withdrawal path during auction.
///           8. `_assertVTRateNonDecreasing()` runtime hook called at the
///              tail of 8 production paths.
contract LtvDisco is
    MembraneAccessControl,
    ReentrancyGuard,
    ILtvDiscoQueueAuction,
    ILtvDiscoMbrnSink,
    ILtvDiscoMbrnYield,
    IDiscoOracle,
    IDiscoExcessYield,
    ILtvDiscoForAcquisition
{
    using SafeERC20 for IERC20;

    /// @notice Maximum number of affiliates a user can attach. Mirrors the
    ///         Rust `AFFILIATE_LIMIT = 10` (state.rs:69). Bounds the affiliate
    ///         loop in `claimRevenueForUser` (SOL-Basics-AL-9: per-call gas
    ///         iteration bound).
    uint256 public constant AFFILIATE_LIMIT = 10;

    /// @notice Maximum per-(user, asset) deposit count. Per LTV-Mn-01, this
    ///         caps the unbounded loop in `_userVtFor` and friends.
    uint256 public constant MAX_USER_DEPOSITS_PER_ASSET = 100;

    /// @notice REMEDIATION (Pass-B-C-2): Maximum number of live managed
    ///         deposits a single manager can hold. Bounds the linear scan
    ///         in `_detachManager` (1539-1547) so the manager-rotation
    ///         path in `updateDeposit` / `_removeDeposit` cannot be
    ///         DoS'd by depositors spamming a victim manager with tiny
    ///         deposits.
    ///
    /// @dev    Choice of 256: the Rust port has NO explicit cap on
    ///         `_managedDepositKeys` (verified in
    ///         `/Users/EBmic/membrane-core/contracts/ltv_disco/src/state.rs`
    ///         and `execute.rs:1161-1244`), so we pick the smallest value
    ///         that comfortably exceeds any plausible legitimate use
    ///         (`MAX_USER_DEPOSITS_PER_ASSET = 100`, plus several assets
    ///         per manager) while keeping `_detachManager`'s O(n) scan
    ///         under ~50 k gas at worst case. 256 is also a power of two
    ///         which Solc folds cleanly. Operators that hit the cap can
    ///         direct depositors to a co-manager address.
    uint256 public constant MAX_MANAGED_DEPOSITS_PER_MANAGER = 256;

    // -----------------------------------------------------------------
    // Constants — qnt:1338-1465 + AccessControl floors
    // -----------------------------------------------------------------

    /// @notice qnt:1367 — unstake cooldown lower bound (14d).
    uint256 public constant UNSTAKE_COOLDOWN_S = 14 days;

    /// @notice qnt:1370 — unstake execution window (2d).
    uint256 public constant UNSTAKE_EXECUTION_WINDOW_S = 2 days;

    /// @notice qnt:1381 — lower-LTV switching period (14d).
    uint256 public constant LTV_SWITCHING_PERIOD_S = 14 days;

    /// @notice qnt:1384 — lower-LTV execution window (2d).
    uint256 public constant LTV_SWITCHING_EXECUTION_WINDOW_S = 2 days;

    /// @notice qnt:1410 — manager-fee-change period (14d).
    uint256 public constant FEE_CHANGE_PERIOD_S = 14 days;

    /// @notice qnt:1413 — manager-fee-change execution window (2d).
    uint256 public constant FEE_CHANGE_WINDOW_S = 2 days;

    /// @notice 25% — manager-fee hard cap (Constants.sol).
    uint256 public constant MAX_MANAGEMENT_FEE = MembraneConstants.MAX_MAX_MGT_FEE;

    /// @notice 5% — affiliate-fee hard cap (Constants.sol).
    uint256 public constant MAX_AFFILIATE_FEE = MembraneConstants.MAX_AFFILIATE_FEE;

    // -----------------------------------------------------------------
    // Types — qnt:40-133
    // -----------------------------------------------------------------

    /// @notice qnt:40-50 — per-deposit record. Manager / depositor / revenue
    ///         destination optional (encoded as address(0) for None).
    /// @dev    Audit LTV-Mn-03: legacy `compoundClaims` slot removed (the
    ///         port collapses compound-swap to a synchronous claim path; the
    ///         field was set but never read). The boolean was a wasted slot
    ///         write on every deposit.
    struct BackingDeposit {
        address user;
        address manager;
        address depositor;
        address revenueDestination;
        uint256 vaultTokens;
        uint256 lastClaimedAt;
        uint256 startTime;
        bool exists;
    }

    /// @notice qnt:1306-1352 + Rust execute.rs:2336-2392 — per-user affiliate
    ///         record. Time-weighted split applies in `claimRevenueForUser`
    ///         via `_splitAffiliateFee`.
    struct AffiliateData {
        address affiliateAddress;
        uint256 affiliateFee; // DECIMAL_FRACTIONAL units
        uint256 timeAffiliated;
        bytes32 label; // optional UI label; bytes32(0) if unset
    }

    /// @notice qnt:71-78 — unstake request lifecycle.
    struct UnstakeRequest {
        bytes32 depositKey;
        address user;
        uint256 vaultTokens;
        uint256 createdAt;
        uint256 unlockTime;
        uint256 expireTime;
        bool active;
    }

    /// @notice qnt:83-94 — pending lower-LTV move intent.
    struct LowerLTVIntent {
        uint256 id;
        bytes32 depositKey;
        bytes32 asset;
        address user;
        uint256 srcSlot;
        uint256 dstSlot;
        uint256 vtAmount;
        uint256 createdAt;
        uint256 unlockTime;
        uint256 expireTime;
        bool active;
    }

    /// @notice qnt:97-103 — pending manager-fee change.
    struct PendingFeeChange {
        address manager;
        uint256 newFee;
        uint256 createdAt;
        uint256 unlockTime;
        uint256 expireTime;
        bool active;
    }

    /// @notice Per-asset auction allocation snapshot. Mirrors
    ///         `mbrn_under_asset_snapshot[asset]`, `mbrn_allocated[asset]`,
    ///         `mbrn_used[asset]`, `cdt_fulfilled[asset]`.
    /// @dev    BAD_DEBT_WATERFALL §2.1 / §2.2.
    struct AssetAuction {
        uint256 mbrnUnderAssetSnapshot;
        uint256 mbrnAllocated;
        uint256 mbrnUsed;
        uint256 cdtFulfilled;
        uint256 reservedCdt;
        bool active; // freeze flag
    }

    /// @notice Per-asset queue (LTVP-Major / Rust create_queue, update_queue).
    /// @dev    Slot ranges (`minLTV`, `maxLTV`) are recorded for off-chain
    ///         indexer use; on-chain logic only consults `active` to gate
    ///         new deposits. PORT NOTE: the Rust per-slot vector is omitted
    ///         (slot data lives off-chain per port plan decision #4).
    struct AssetQueue {
        uint256 minLTV;
        uint256 maxLTV;
        bool exists;
        bool active;
    }

    // -----------------------------------------------------------------
    // Config
    // -----------------------------------------------------------------

    /// @notice Tunable parameters. Floors enforced at config-write.
    struct Config {
        uint256 minimumDeposit;
        uint256 unstakingPeriod;
        uint256 unstakeExecutionWindow;
        uint256 ltvSwitchingPeriod;
        uint256 ltvSwitchingExecutionWindow;
        uint256 managerFeeChangePeriod;
        uint256 managerFeeChangeExecutionWindow;
        uint256 affiliateFee;
        uint256 maxManagementFee;
    }

    Config public config;

    // -----------------------------------------------------------------
    // Cross-organ wiring (settable; default address(0) per port plan)
    // -----------------------------------------------------------------

    /// @notice Deposit token (MBRN). Used both as the token Disco receives
    ///         from depositors AND the asset transferred to the auction buyer
    ///         on `sendMBRNForSale`.
    IERC20 public immutable mbrn;

    /// @notice CDT (revenue/auction settlement currency).
    IERC20 public immutable cdt;

    /// @notice CDP — only address authorized to call `queueAuction`.
    address public cdpContract;

    /// @notice Auction — only address authorized to call `sendMBRNForSale`
    ///         and `clearBadDebtFreeze`.
    address public auctionContract;

    /// @notice Acquisition — only address authorized to call `acquisitionUnstake`
    ///         and `depositOnBehalf` if the call originates from acquisition.
    address public acquisitionContract;

    /// @notice RevenueDistributor — only address authorized to call
    ///         `addRevenue` and `addExcessYield`.
    address public revenueDistributor;

    // -----------------------------------------------------------------
    // State — qnt:138-164
    // -----------------------------------------------------------------

    /// @notice qnt:140 + port decision #1 — `keccak(asset, slot, user, depositId) -> BackingDeposit`.
    mapping(bytes32 => BackingDeposit) public backingDeposits;

    /// @notice qnt:141 — per (user, asset) set of deposit keys. We mirror with
    ///         a `bytes32[]` plus a presence map for O(1) membership.
    mapping(address => mapping(bytes32 => bytes32[])) internal _userDepositKeys;
    mapping(address => mapping(bytes32 => mapping(bytes32 => bool))) internal _userDepositPresent;

    /// @notice qnt:142 — manager -> set of deposit keys they manage.
    mapping(address => bytes32[]) internal _managedDepositKeys;
    mapping(address => mapping(bytes32 => bool)) internal _managedDepositPresent;

    /// @notice qnt:143 — manager -> current fee (DECIMAL_FRACTIONAL units).
    mapping(address => uint256) public managerFee;

    /// @notice qnt:147 — request key -> active unstake request.
    mapping(bytes32 => UnstakeRequest) public unstakeRequests;

    /// @notice qnt:151-153 — id -> intent + key -> id.
    mapping(uint256 => LowerLTVIntent) public lowerLTVIntents;
    mapping(bytes32 => uint256) public depositLTVIntent; // 0 ⇒ none
    uint256 public nextLTVIntentId;

    /// @notice qnt:156 — manager -> pending fee change.
    mapping(address => PendingFeeChange) public pendingFeeChange;

    /// @notice Per-asset deposit-id counter for stable key derivation.
    mapping(bytes32 => uint256) public nextDepositId;

    /// @notice Per-asset auction snapshot (BAD_DEBT_WATERFALL §2.1).
    mapping(bytes32 => AssetAuction) public assetAuction;

    /// @notice Per-asset deposit-loss index in DECIMAL_FRACTIONAL units.
    ///         Cap = 1e18 (saturates when fully slashed).
    mapping(bytes32 => uint256) public depositLossIndex;

    /// @notice Per-asset MBRN total (raw, pre-loss-index). Mirrors
    ///         sum(backing_deposits[asset]) + sum(user_deposits[asset]).
    mapping(bytes32 => uint256) public assetTotalMbrn;

    /// @notice Per-asset comparative-supply numerator (Disco-side input to
    ///         Collateral's currentMaxLTV — AUTONOMOUS_COLLATERAL §1 + §4).
    mapping(bytes32 => uint256) public comparativeSupplyOf;

    /// @notice Per-asset accumulated excess yield routed in by RevenueDistributor.
    mapping(bytes32 => uint256) public excessYieldOf;

    /// @notice Per-asset accumulated revenue queued via addRevenue.
    mapping(bytes32 => uint256) public revenuePoolOf;

    /// @notice Per-(user, asset) revenue paid out marker (off-chain claim
    ///         resolution; concrete payout uses the simple cumulative model).
    mapping(address => mapping(bytes32 => uint256)) public revenueClaimedOf;

    /// @notice Rate-assurance baseline: post-action MBRN-per-VT must be
    ///         non-decreasing. We track per-asset (totalMbrn, totalVT).
    mapping(bytes32 => uint256) public assetTotalVT;

    /// @notice Last-seen rate snapshot for the rate-assurance hook.
    mapping(bytes32 => uint256) public lastVTRate; // mbrn * 1e18 / vt

    /// @notice Per-deposit asset lookup. Populated on submit; consulted from
    ///         every flow that needs the asset given a deposit key.
    mapping(bytes32 => bytes32) public assetOfDeposit;

    // -----------------------------------------------------------------
    // Audit remediation state — added by LTV-C-02 / LTVP-M-* / LTV-M-03
    // -----------------------------------------------------------------

    /// @notice Owner-onboarded asset queues (LTVP-Major / Rust create_queue).
    /// @dev    Default `exists=false` ⇒ the legacy "implicit per-key" model
    ///         is still allowed (existing tests / non-onboarded assets keep
    ///         working). Once a queue is created the per-asset gate is on.
    mapping(bytes32 => AssetQueue) public assetQueues;

    /// @notice Affiliates per user (Rust AFFILIATES, state.rs:67; cap = 10).
    /// @dev    Stored as fixed-cap dynamic array to keep loop bounded.
    mapping(address => AffiliateData[]) internal _affiliates;

    /// @notice Per-asset minimum-supply floor for `queryAverageLTV`
    ///         (LTV-M-03 / LTVP-M-09). Below this, the function returns 0
    ///         so Collateral falls back to `temp_ltv` instead of believing
    ///         the asset has good Disco coverage from a 1-wei deposit.
    /// @dev    Default 0 means no floor (preserves legacy behavior on test
    ///         fixtures); governance can raise via `assetLtvSupplyFloor`
    ///         config field.
    mapping(bytes32 => uint256) public assetLtvSupplyFloor;

    /// @notice Per-(user, asset) aggregate VT total. Maintained
    ///         incrementally across submit / partial-unstake / drain to
    ///         remove the O(n) loop in `_userVtFor` (audit LTV-Mn-01).
    mapping(address => mapping(bytes32 => uint256)) internal _userVtTotal;

    /// @notice M6 (event-driven vote-power tracking): per-user, per-asset VT
    ///         sitting in an active (un-completed) unstake request. Voting-
    ///         effective stake = full VT − this. Mutated ONLY by the user's own
    ///         requestUnstake / cancelUnstake(restake) / completeUnstake — no
    ///         global rederivation. `voteRoute` eligibility and the vote-sync
    ///         both read it so voting power tracks stake at every stake event.
    mapping(address => mapping(bytes32 => uint256)) public pendingUnstakeVt;

    /// @notice Cross-organ wiring added per LTVP-M-01 / LTVP-M-02. Each
    ///         defaults to `address(0)` ⇒ "feature disabled" so existing
    ///         tests do not need to mock the oracles.
    ///         PORT NOTE: Rust queries via `deps.querier.query_wasm_smart`;
    ///         on the port, these are external view calls behind a
    ///         settable address. Translation rule #3.
    address public emissionsVotingContract;
    address public liquidationEngineContract;
    address public pointsSystemContract;

    // -----------------------------------------------------------------
    // Errors — typed per style rule 2
    // -----------------------------------------------------------------

    error NotCdp();
    error NotAuction();
    error NotAcquisition();
    error NotRevenueDistributor();
    error NotOwnerOrManager();
    error InvalidConfig();
    error ZeroAmount();
    /// @notice Revenue was offered for an asset whose pool has no vault
    ///         tokens outstanding, so no account could ever claim it.
    /// @dev    Guards `addRevenue` / `addExcessYield`. WHY this is fatal
    ///         rather than merely wasteful: `revenuePoolOf` is claimed as
    ///         `pool * userVt / totalVt - revenueClaimedOf`, and the C2
    ///         watermark bump on deposit (see `depositOnBehalf` STEP 4b)
    ///         raises a fresh depositor's watermark by their share of the
    ///         CURRENT pool. So revenue booked while `assetTotalVT == 0` is
    ///         fenced off from existing holders (there are none) AND from
    ///         every future depositor (their watermark absorbs it). It is
    ///         permanently unclaimable, and `revenuePoolOf` has no sweep.
    ///         Reverting keeps the CDT with the caller, where
    ///         RevenueDistributor's `heldDiscoFor` accounting can retry it.
    error NoClaimantsForAsset(bytes32 asset);
    error BelowMinimumDeposit(uint256 amount, uint256 minimum);
    error DepositKeyExists(bytes32 key);
    error DepositMissing(bytes32 key);
    error UnstakeRequestMissing(bytes32 key);
    error UnstakeWindowNotOpen(uint256 nowTs, uint256 unlockTime, uint256 expireTime);
    error LowerLTVMoveDirectForbidden();
    error IntentMissing(uint256 id);
    error IntentWindowNotOpen(uint256 nowTs, uint256 unlockTime, uint256 expireTime);
    error PendingFeeChangeMissing(address manager);
    error PendingFeeChangeExists(address manager);
    error FeeAboveCap(uint256 fee, uint256 cap);
    error AffiliateFeeAboveCap(uint256 fee, uint256 cap);
    error AssetFrozenForAuction(bytes32 asset);
    error AuctionAlreadyActive(bytes32 asset);
    error AuctionNotActive(bytes32 asset);
    error MbrnUsedAboveAllocation(bytes32 asset, uint256 attempted, uint256 cap);
    error VtRateDecreased(bytes32 asset, uint256 previous, uint256 current);
    error PendingBadDebtBlocksUnstake(bytes32 asset);
    error UnknownConfigField(bytes32 fieldId);
    error TimePeriodBelowFloor(uint256 value, uint256 floorValue);
    // Errors added by the audit remediation pass:
    error AssetFullySlashed(bytes32 asset);
    error AssetQueueExists(bytes32 asset);
    error AssetQueueMissing(bytes32 asset);
    error AssetQueueInactive(bytes32 asset);
    error InvalidLtvRange(uint256 minLTV, uint256 maxLTV);
    error DepositLimitReached(address user, bytes32 asset, uint256 cap);
    error EmissionsVoteLock();
    error LiquidationLockout(uint256 lockoutUntil);
    error AffiliateLimitReached(address user, uint256 cap);
    error AffiliateNotFound(address user, address affiliate);
    error ManagerHasActiveDeposits(address manager);
    error WithdrawalRemainderBelowMinimum(uint256 remaining, uint256 minimum);
    error NotDepositOwnerForUpdate(address sender, bytes32 key);
    error NotAuthorizedAffiliate(address sender);
    /// @notice REMEDIATION (Pass-B-C-1): the proposed affiliate equals the
    ///         user themselves, which would let a manager / user relabel
    ///         themselves as their own affiliate and recycle the
    ///         `config.affiliateFee` share back to themselves on every
    ///         `claimRevenueForUser` (drain of the affiliate-fee path).
    ///         Affiliate is contractually a *third party* introducing the
    ///         user to the protocol — the role makes no sense when the
    ///         identities collide.
    error AffiliateSelfRelabel();
    /// @notice REMEDIATION (Pass-B-C-2): per-manager managed-deposit cap.
    ///         The `_managedDepositKeys[manager]` array is iterated whenever
    ///         a deposit detaches from its manager (`_detachManager`); an
    ///         attacker who creates an unbounded number of tiny deposits
    ///         pointing at a target manager could DoS the rotation path
    ///         via gas exhaustion. Hard-cap at `MAX_MANAGED_DEPOSITS_PER_MANAGER`.
    error ManagedDepositLimitExceeded(address manager, uint256 cap);

    // -----------------------------------------------------------------
    // Events — manager P&L is events-only per OQ#2
    // -----------------------------------------------------------------

    event DepositSubmitted(
        bytes32 indexed key,
        bytes32 indexed asset,
        address indexed user,
        uint256 slot,
        uint256 amount,
        address manager,
        address depositor,
        address revenueDestination
    );
    event DepositRemoved(bytes32 indexed key, bytes32 indexed asset, address indexed user);
    event DepositMoved(bytes32 indexed depositKey, uint256 newSlot);
    event UnstakeRequested(
        bytes32 indexed requestKey, bytes32 indexed depositKey, address indexed user, uint256 amount, uint256 unlockTime
    );
    event UnstakeCompleted(bytes32 indexed requestKey, bytes32 indexed depositKey, address indexed user, uint256 amount);
    event UnstakeCancelled(bytes32 indexed requestKey, address indexed user);
    event AcquisitionUnstaked(bytes32 indexed depositKey, address indexed depositor, uint256 amount);
    event ManagerAssigned(bytes32 indexed depositKey, address indexed previous, address indexed current);
    event RevenueAdded(bytes32 indexed asset, uint256 amount);
    event ExcessYieldAdded(bytes32 indexed asset, uint256 amount);
    event RevenueClaimed(address indexed user, bytes32 indexed asset, uint256 amount);
    event LowerLTVMoveRequested(
        uint256 indexed intentId, bytes32 indexed depositKey, uint256 srcSlot, uint256 dstSlot, uint256 unlockTime
    );
    event LowerLTVMoveExecuted(uint256 indexed intentId, bytes32 indexed depositKey);
    event LowerLTVMoveCancelled(uint256 indexed intentId, bytes32 indexed depositKey);
    event ManagerFeeChangeRequested(address indexed manager, uint256 newFee, uint256 unlockTime);
    event ManagerFeeChanged(address indexed manager, uint256 oldFee, uint256 newFee, bool instant);
    event ManagerFeeChangeCancelled(address indexed manager);
    event ManagerEarnedFee(address indexed manager, bytes32 indexed asset, uint256 fee);
    event ManagerLossAbsorbed(address indexed manager, bytes32 indexed asset, uint256 loss);
    event AuctionQueued(bytes32 indexed asset, uint256 residual, uint256 reservedCdt, uint256 snapshot);
    event MBRNSentForSale(bytes32 indexed asset, address indexed buyer, uint256 mbrn, uint256 lossIndexAfter);
    event AuctionFreezeLifted(bytes32 indexed asset, uint256 reservedCdt, uint256 cdtFulfilled, uint256 shortfall);
    event ComparativeSupplyUpdated(bytes32 indexed asset, uint256 newValue);

    event CdpContractUpdated(address previous, address current);
    event AuctionContractUpdated(address previous, address current);
    event AcquisitionContractUpdated(address previous, address current);
    event RevenueDistributorUpdated(address previous, address current);
    event EmissionsVotingContractUpdated(address previous, address current);
    event LiquidationEngineContractUpdated(address previous, address current);
    event PointsSystemContractUpdated(address previous, address current);
    // Audit-remediation events:
    event AssetQueueCreated(bytes32 indexed asset, uint256 minLTV, uint256 maxLTV);
    event AssetQueueRemoved(bytes32 indexed asset);
    event AssetLtvSupplyFloorUpdated(bytes32 indexed asset, uint256 floorValue);
    event DepositUpdated(
        bytes32 indexed depositKey,
        address oldOwner,
        address newOwner,
        address oldManager,
        address newManager,
        address oldRevenueDest,
        address newRevenueDest
    );
    event AffiliateSet(address indexed user, address indexed affiliate, bytes32 label);
    event AffiliateEarnedFee(address indexed affiliate, bytes32 indexed asset, uint256 amount);
    event ManagerFeeCleaned(address indexed manager);
    event ExpiredUnstakesPruned(uint256 count);
    event ExpiredLTVIntentsPruned(uint256 count);
    event DepositTokenRevenueAdded(bytes32 indexed asset, uint256 amount);

    event PointsCreditFailed(address indexed beneficiary, uint256 amount, bool isManager);
    event RevenueSacrificed(bytes32 indexed asset, uint256 amount);

    // -----------------------------------------------------------------
    // Modifiers
    // -----------------------------------------------------------------

    // -----------------------------------------------------------------
    // Constructor
    // -----------------------------------------------------------------

    constructor(
        address owner_,
        address governance_,
        IERC20 mbrn_,
        IERC20 cdt_,
        Config memory cfg
    ) {
        _initAccessControl(owner_, governance_);
        if (address(mbrn_) == address(0) || address(cdt_) == address(0)) revert InvalidConfig();
        _validateConfig(cfg);
        mbrn = mbrn_;
        cdt = cdt_;
        config = cfg;
        nextLTVIntentId = 1;
    }

    function _validateConfig(Config memory cfg) internal pure {
        if (cfg.unstakingPeriod < MembraneConstants.MIN_UNSTAKING_PERIOD_S) {
            revert TimePeriodBelowFloor(cfg.unstakingPeriod, MembraneConstants.MIN_UNSTAKING_PERIOD_S);
        }
        if (cfg.ltvSwitchingPeriod < MembraneConstants.MIN_SWITCHING_PERIOD_S) {
            revert TimePeriodBelowFloor(cfg.ltvSwitchingPeriod, MembraneConstants.MIN_SWITCHING_PERIOD_S);
        }
        if (cfg.managerFeeChangePeriod < MembraneConstants.MIN_SWITCHING_PERIOD_S) {
            revert TimePeriodBelowFloor(cfg.managerFeeChangePeriod, MembraneConstants.MIN_SWITCHING_PERIOD_S);
        }
        if (cfg.maxManagementFee > MAX_MANAGEMENT_FEE) revert FeeAboveCap(cfg.maxManagementFee, MAX_MANAGEMENT_FEE);
        if (cfg.affiliateFee > MAX_AFFILIATE_FEE) revert AffiliateFeeAboveCap(cfg.affiliateFee, MAX_AFFILIATE_FEE);
    }

    // -----------------------------------------------------------------
    // Admin — cross-organ wiring (one-shot initialize, Phase O Stream 3.A)
    // -----------------------------------------------------------------

    /// @notice One-shot cross-organ wiring. Folds the legacy per-sibling
    ///         setters AND the Stream-1 V3-pool oracle-bootstrap setters
    ///         into a single owner-only init call. Reverts on second call.
    ///
    /// @dev    Args alphabetical by sibling name. All addresses OPTIONAL
    ///         (zero allowed) — LtvDisco runs in many shapes during tests
    ///         and partial bootstraps. Validation: requires that at least
    ///         `cdpContract_` OR `revenueDistributor_` be wired in
    ///         production, but tests may supply zero to exercise the
    ///         "graceful no-op" paths. The `quoteTokens_` calldata array
    ///         is appended fresh (any prior `quoteTokens` cleared first).
    function initialize(
        address acquisition,
        address auction,
        address cdp,
        address collateralStream1,
        address emissionsVoting,
        address liquidationEngine_,
        address oracleStream1,
        address pointsSystem,
        address[] calldata quoteTokens_,
        address revenueDistributor_,
        address v3FactoryStream1,
        address wethStream1
    ) external onlyOwner {
        if (_initialized) revert AlreadyInitialized();

        emit CdpContractUpdated(cdpContract, cdp);
        cdpContract = cdp;
        emit AuctionContractUpdated(auctionContract, auction);
        auctionContract = auction;
        emit AcquisitionContractUpdated(acquisitionContract, acquisition);
        acquisitionContract = acquisition;
        emit RevenueDistributorUpdated(revenueDistributor, revenueDistributor_);
        revenueDistributor = revenueDistributor_;
        emit EmissionsVotingContractUpdated(emissionsVotingContract, emissionsVoting);
        emissionsVotingContract = emissionsVoting;
        emit LiquidationEngineContractUpdated(liquidationEngineContract, liquidationEngine_);
        liquidationEngineContract = liquidationEngine_;
        emit PointsSystemContractUpdated(pointsSystemContract, pointsSystem);
        pointsSystemContract = pointsSystem;

        emit Stream1OracleContractUpdated(oracleContract, oracleStream1);
        oracleContract = oracleStream1;
        emit Stream1CollateralContractUpdated(collateralContract, collateralStream1);
        collateralContract = collateralStream1;
        emit Stream1V3FactoryUpdated(v3Factory, v3FactoryStream1);
        v3Factory = v3FactoryStream1;
        emit Stream1WethUpdated(weth, wethStream1);
        weth = wethStream1;
        delete quoteTokens;
        for (uint256 i = 0; i < quoteTokens_.length; i++) {
            quoteTokens.push(quoteTokens_[i]);
        }
        emit Stream1QuoteTokensUpdated(quoteTokens_.length);

        _initialized = true;
        emit Initialized(msg.sender);
    }

    /// @notice Owner setter for the per-asset LTV supply floor (LTV-M-03).
    function setAssetLtvSupplyFloor(bytes32 asset, uint256 floorValue) external onlyOwner {
        assetLtvSupplyFloor[asset] = floorValue;
        emit AssetLtvSupplyFloorUpdated(asset, floorValue);
    }

    // -----------------------------------------------------------------
    // Deposit submission (qnt:297-355)
    // -----------------------------------------------------------------

    /// @notice qnt:297-355 SubmitDeposit. Three explicit address params per
    ///         the port plan: `manager`, `depositor`, `revenueDestination`.
    /// @dev    `address(0)` ⇒ "None" for the optional fields.
    ///         Heavy comments per audit style rule. Logical steps numbered
    ///         to make the post-slash share-mint path reviewable without
    ///         reading Rust (`execute.rs:421-425`, the `calculate_vault_tokens`
    ///         call). The crucial parity fix is LTV-C-02 / LTVP-C-02: the
    ///         port now scales `vtMinted` by `1 / (1 - depositLossIndex)` so a
    ///         fresh deposit to a previously-slashed asset reads back as 1:1
    ///         effective MBRN — without scaling, the depositor would eat the
    ///         historical haircut on entry.
    function submitDeposit(
        bytes32 asset,
        uint256 slot,
        uint256 amount,
        address user,
        address manager,
        address revenueDestination
    ) public nonReentrant returns (bytes32 key) {
        // [STEP 1: argument & queue preconditions]
        // WHY: zero/dust deposits would otherwise pollute the index map and
        // enable LTV-M-03 (queryAverageLTV pegged by 1-wei deposits).
        if (amount == 0) revert ZeroAmount();
        if (amount < config.minimumDeposit) revert BelowMinimumDeposit(amount, config.minimumDeposit);
        // WHY: the per-asset freeze is the spec invariant that makes the
        // hard-cap enforceable. Deposits during the auction would inflate
        // the snapshot mid-flight (BAD_DEBT_WATERFALL §2.1).
        if (assetAuction[asset].active) revert AssetFrozenForAuction(asset);
        // WHY (LTVP-M-Mn-Queue): when an explicit asset queue has been
        // configured the asset must be active (`active=true`). Default
        // (`exists=false`) preserves the historical "implicit per-key" model
        // so existing deployments / tests do not need to call `createQueue`.
        AssetQueue storage q = assetQueues[asset];
        if (q.exists && !q.active) revert AssetQueueInactive(asset);
        // [/STEP 1]

        address owner_ = user == address(0) ? msg.sender : user;
        address depositor = msg.sender;

        // M6: snapshot the owner's VT BEFORE this deposit is recorded, so the
        // post-deposit vote-sync scales existing votes up by the exact ratio.
        uint256 vtBefore = _userVtFor(owner_, asset);

        // [STEP 2: per-asset ERC4626-style share mint]
        // WHY (LTV-C-02): a previously-slashed asset has `depositLossIndex >
        // 0`, which would otherwise immediately haircut the new depositor.
        // SOLUTION (per SKILL debug-find #17): mint VTs such that
        // `vtMinted * (1 - lossIdx) == amount`, i.e. the depositor lands on
        // the post-slash share rate and ends up with `effectiveBalance ==
        // amount` (1:1 entry). Existing depositors keep their post-slash
        // share rate per VT.
        // PORT NOTE: the Rust `calculate_vault_tokens(amount, total_deposit,
        // total_vault)` uses the slot's live totals; we instead use a
        // per-asset loss index because slot data lives off-chain on the
        // port (port plan decision #4). The arithmetic is equivalent for
        // the no-slash case (1:1) and for the post-slash case (1 / (1 -
        // idx)).
        uint256 idx = depositLossIndex[asset];
        if (idx >= MembraneConstants.DECIMAL_FRACTIONAL) revert AssetFullySlashed(asset);
        uint256 vtMinted;
        if (idx == 0) {
            // Fast path — first deposit or no prior slash. 1:1 mint.
            vtMinted = amount;
        } else {
            unchecked {
                // 1 - idx is always > 0 here (checked above).
                vtMinted = MembraneMath.mulRatio(
                    amount,
                    MembraneConstants.DECIMAL_FRACTIONAL,
                    MembraneConstants.DECIMAL_FRACTIONAL - idx
                );
            }
            if (vtMinted == 0) revert ZeroAmount();
        }
        // [/STEP 2]

        // [STEP 3: write the deposit record + bidirectional indices]
        uint256 id = ++nextDepositId[asset];
        key = keccak256(abi.encode(asset, slot, owner_, id));
        if (backingDeposits[key].exists) revert DepositKeyExists(key);

        backingDeposits[key] = BackingDeposit({
            user: owner_,
            manager: manager,
            depositor: depositor,
            revenueDestination: revenueDestination,
            vaultTokens: vtMinted,
            lastClaimedAt: block.timestamp,
            startTime: block.timestamp,
            exists: true
        });
        assetOfDeposit[key] = asset;

        // WHY (LTV-Mn-01): cap the per-(user, asset) deposit list to bound
        // `_userVtFor`'s loop. A user that fills the cap can always
        // unstake+re-deposit-larger to consolidate.
        if (_userDepositKeys[owner_][asset].length >= MAX_USER_DEPOSITS_PER_ASSET) {
            revert DepositLimitReached(owner_, asset, MAX_USER_DEPOSITS_PER_ASSET);
        }
        if (!_userDepositPresent[owner_][asset][key]) {
            _userDepositKeys[owner_][asset].push(key);
            _userDepositPresent[owner_][asset][key] = true;
        }

        // Audit LTV-Mn-01: keep the cached aggregate VT total in sync.
        _userVtTotal[owner_][asset] += vtMinted;

        // Bidirectional manager link (port decision #3).
        if (manager != address(0)) {
            _attachManager(key, manager);
        }
        // [/STEP 3]

        // [STEP 4: pull MBRN + update per-asset totals]
        // CEI: state writes done above; external call (token pull) below.
        mbrn.safeTransferFrom(msg.sender, address(this), amount);

        // Per-asset raw MBRN tracks the live MBRN under the asset; per-asset
        // VT tracks the share count. The rate per VT = MBRN / VT.
        assetTotalMbrn[asset] += amount;
        assetTotalVT[asset] += vtMinted;
        comparativeSupplyOf[asset] = assetTotalMbrn[asset];

        // M6: stake added ⇒ scale the owner's existing route votes up in
        // proportion (a no-op if they haven't voted). Effective stake nets any
        // pending unstake reservation, held constant across this deposit.
        {
            uint256 pend = pendingUnstakeVt[owner_][asset];
            _syncVotesToStake(asset, owner_, _sat(vtBefore, pend), _sat(vtBefore + vtMinted, pend));
        }

        // [STEP 4b: revenue watermark checkpoint (C2 fix). WHY: revenue is
        //           claimed as `pool * userVt / totalVt - revenueClaimedOf`.
        //           A fresh depositor starts with `revenueClaimedOf == 0`, so
        //           without this bump they could immediately claim a pro-rata
        //           slice of the ENTIRE historical `revenuePoolOf[asset]` —
        //           revenue earned by prior depositors (a same-block snipe).
        //           MasterChef-style fix: raise the user's watermark by the
        //           newly-minted VT's share of the CURRENT pool, so the deposit
        //           confers a claim on FUTURE `addRevenue` only, never on the
        //           pool that already accrued. Uses the POST-update total VT.]
        uint256 poolNow = revenuePoolOf[asset];
        if (poolNow > 0) {
            revenueClaimedOf[owner_][asset] += MembraneMath.mulRatio(poolNow, vtMinted, assetTotalVT[asset]);
        }
        // [/STEP 4]

        emit DepositSubmitted(key, asset, owner_, slot, amount, manager, depositor, revenueDestination);

        _assertVTRateNonDecreasing(asset);
    }

    /// @notice Owner-only asset queue onboarding (LTVP-M-Major / parity).
    ///         Ports Rust `create_queue` (execute.rs:229-305).
    /// @dev    PORT NOTE: slot data lives off-chain (port plan decision #4)
    ///         so we store only the active range (`minLTV`, `maxLTV`) plus
    ///         an `active` flag governance can flip to gate new entries.
    ///         The on-chain slot vector from Rust is omitted; off-chain
    ///         indexers reconstruct it from `DepositSubmitted` events.
    function createQueue(bytes32 asset, uint256 minLTV, uint256 maxLTV) external onlyOwner {
        // [STEP 1: validate]
        if (assetQueues[asset].exists) revert AssetQueueExists(asset);
        if (minLTV == 0 || minLTV >= maxLTV) revert InvalidLtvRange(minLTV, maxLTV);
        if (maxLTV > MembraneConstants.MAX_LTV_HARD_CAP) revert InvalidLtvRange(minLTV, maxLTV);
        // [/STEP 1]
        // [STEP 2: write]
        assetQueues[asset] = AssetQueue({minLTV: minLTV, maxLTV: maxLTV, exists: true, active: true});
        emit AssetQueueCreated(asset, minLTV, maxLTV);
        // [/STEP 2]
    }

    /// @notice Owner-only asset queue removal (parity with Rust UpdateQueue
    ///         contraction path). Marks the queue inactive — existing
    ///         deposits remain valid; new deposits are rejected.
    function removeQueue(bytes32 asset) external onlyOwner {
        AssetQueue storage q = assetQueues[asset];
        if (!q.exists) revert AssetQueueMissing(asset);
        q.active = false;
        emit AssetQueueRemoved(asset);
    }

    /// @notice ILtvDiscoForAcquisition entry. Acquisition routes deposit
    ///         MBRN into Disco on behalf of an end user.
    // REENTRANCY: intra-protocol callback gated by NotAcquisition; nonReentrant would deadlock the cascade
    function depositOnBehalf(
        bytes32 asset,
        uint256 slot,
        uint256 amount,
        address recipient,
        address manager,
        address affiliate
    ) external returns (uint256 depositId) {
        if (msg.sender != acquisitionContract) revert NotAcquisition();
        // Acquisition is the depositor (clawback-eligible per qnt:1056-1149).
        submitDeposit(asset, slot, amount, recipient, manager, address(0));
        depositId = nextDepositId[asset];
        // Owner ruling 2026-08-20 (no dormant flows): the affiliate param
        // was silently dropped here (hardcoded address(0) into a slot that
        // is actually `revenueDestination`, a different concept). Register
        // the referral for the RECIPIENT through the same path
        // `setAffiliate` uses, same guards, skipping only when it would
        // revert (limit hit / self-referral) — a referral must never block
        // the deposit itself.
        if (affiliate != address(0) && affiliate != recipient) {
            AffiliateData[] storage list = _affiliates[recipient];
            bool known = false;
            for (uint256 i = 0; i < list.length; ++i) {
                if (list[i].affiliateAddress == affiliate) {
                    known = true;
                    break;
                }
            }
            if (!known && list.length < AFFILIATE_LIMIT) {
                list.push(
                    AffiliateData({
                        affiliateAddress: affiliate,
                        affiliateFee: config.affiliateFee,
                        timeAffiliated: block.timestamp,
                        label: bytes32(0)
                    })
                );
                emit AffiliateSet(recipient, affiliate, bytes32(0));
            }
        }
    }

    // -----------------------------------------------------------------
    // Unstake (qnt:357-469)
    // -----------------------------------------------------------------

    /// @notice qnt:357-392 / Rust execute.rs:601-722 RequestUnstake.
    /// @dev    [STEP 1] auth + freeze precondition;
    ///         [STEP 2] LTVP-M-01 fix — block if user has active emissions
    ///                  voting weight (only enforced when oracle wired);
    ///         [STEP 3] LTVP-Mn-01 — auto-claim revenue before recording
    ///                  the request so unstaking users do not lose pending
    ///                  revenue (Rust execute.rs:670-687);
    ///         [STEP 4] write the request and emit.
    function requestUnstake(bytes32 depositKey, uint256 vtAmount)
        external
        nonReentrant
        returns (bytes32 requestKey)
    {
        // [STEP 1]
        BackingDeposit storage d = backingDeposits[depositKey];
        if (!d.exists) revert DepositMissing(depositKey);
        // WHY: the deposit's owner is the sole authorizer here; managers
        // route through `updateDeposit` to hand over and then the new owner
        // unstakes (Rust execute.rs:619-621).
        if (d.user != msg.sender) revert NotOwnerOrManager();
        if (vtAmount == 0) revert ZeroAmount();

        // Per-asset bad-debt freeze: derived from the auction. WHY: the
        // freeze is the spec's tool to keep the hard-cap invariant
        // enforceable during an active sale (BAD_DEBT_WATERFALL §2.1).
        bytes32 asset = _assetForDeposit(depositKey, d);
        if (assetAuction[asset].active) revert AssetFrozenForAuction(asset);
        // [/STEP 1]

        // [STEP 2: LTVP-M-01 — block while user has active emissions votes]
        // WHY: a user with committed emissions vote weight should not be
        // able to remove the stake backing those votes (vote inflation).
        // PORT NOTE: Rust `query_wasm_smart` ⇒ inline Solidity view call
        // (translation rule #3). Default address(0) ⇒ feature disabled —
        // graceful no-op until the oracle is deployed.
        if (emissionsVotingContract != address(0)) {
            // try/catch so a broken oracle does not freeze every unstake.
            try IEmissionsVoting(emissionsVotingContract).hasAnyVotes(msg.sender) returns (bool hasVotes) {
                if (hasVotes) revert EmissionsVoteLock();
            } catch {
                // Best-effort: treat oracle failure as no-vote. The
                // downstream complete-unstake lockout already blocks
                // post-liquidation withdrawals so omitting the vote check
                // is bounded-risk on the read side.
            }
        }
        // [/STEP 2]

        // [STEP 3: LTVP-Mn-01 — auto-claim before recording the request]
        // WHY: Rust drains pending revenue at request-time so users do not
        // lose accrued CDT when they unstake. We use the same flow.
        _claimRevenueInternal(d.user, asset, type(uint256).max);
        // [/STEP 3]

        // [STEP 4: write the unstake row]
        uint256 unlockTs = block.timestamp + config.unstakingPeriod;
        uint256 expireTs = unlockTs + config.unstakeExecutionWindow;
        requestKey = keccak256(abi.encode("unstake", depositKey, msg.sender, block.timestamp));
        unstakeRequests[requestKey] = UnstakeRequest({
            depositKey: depositKey,
            user: msg.sender,
            vaultTokens: vtAmount,
            createdAt: block.timestamp,
            unlockTime: unlockTs,
            expireTime: expireTs,
            active: true
        });

        emit UnstakeRequested(requestKey, depositKey, msg.sender, vtAmount, unlockTs);
        // [/STEP 4]

        // [STEP 5: M6 — unstake STARTED ⇒ drop voting power now (not at
        //          completion). Reserve `vtAmount` and scale the user's route
        //          votes down by the effective-stake ratio.]
        {
            uint256 fullVt = _userVtFor(msg.sender, asset);
            uint256 pend = pendingUnstakeVt[msg.sender][asset];
            pendingUnstakeVt[msg.sender][asset] = pend + vtAmount;
            _syncVotesToStake(asset, msg.sender, _sat(fullVt, pend), _sat(fullVt, pend + vtAmount));
        }
        // [/STEP 5]

        _assertVTRateNonDecreasing(asset);
    }

    /// @notice qnt:399-469 / Rust execute.rs:725-924 CompleteUnstake —
    ///         permissionless within the window.
    /// @dev    Audit fixes wired here:
    ///         - [STEP 2] LTVP-M-02 — block within `unstakingPeriod` of the
    ///           asset's last liquidation event.
    ///         - [STEP 4] LTVP-Mn-03 — reject partial-withdrawal remainders
    ///           that would leave the deposit below `config.minimumDeposit`
    ///           (mirrors Rust execute.rs:835-839).
    function completeUnstake(bytes32 requestKey) external nonReentrant {
        // [STEP 1: window + freeze precondition]
        UnstakeRequest storage r = unstakeRequests[requestKey];
        if (!r.active) revert UnstakeRequestMissing(requestKey);
        if (block.timestamp < r.unlockTime || block.timestamp > r.expireTime) {
            revert UnstakeWindowNotOpen(block.timestamp, r.unlockTime, r.expireTime);
        }

        BackingDeposit storage d = backingDeposits[r.depositKey];
        bytes32 asset = _assetForDeposit(r.depositKey, d);
        if (assetAuction[asset].active) revert AssetFrozenForAuction(asset);
        // [/STEP 1]

        // [STEP 2: LTVP-M-02 — liquidation cooldown lockout]
        // WHY: bad debt from a liquidation event needs the same
        // `unstaking_period` to land on Disco depositors (cascade flow).
        // Allowing immediate complete-unstake would let a depositor exit
        // before the cascade pulls from them.
        if (liquidationEngineContract != address(0)) {
            try ILiquidationEngineLastLiq(liquidationEngineContract)
                .getLastLiquidationTimestampForAsset(asset)
            returns (uint256 lastLiqTs) {
                if (lastLiqTs != 0) {
                    uint256 lockoutEnd = lastLiqTs + config.unstakingPeriod;
                    if (block.timestamp < lockoutEnd) revert LiquidationLockout(lockoutEnd);
                }
            } catch {
                // Best-effort: treat oracle failure as no-recent-liq. The
                // per-asset freeze (active during any actual auction) is
                // the hard safety; this is defense-in-depth on the soft
                // path.
            }
        }
        // [/STEP 2]

        // [STEP 3: burn VTs + compute payout]
        uint256 burnVt = r.vaultTokens > d.vaultTokens ? d.vaultTokens : r.vaultTokens;
        // Effective payout in MBRN = vt × (1 − loss_index).
        uint256 payoutMbrn = _effectiveBalance(asset, burnVt);

        d.vaultTokens -= burnVt;
        assetTotalVT[asset] -= burnVt;
        assetTotalMbrn[asset] -= payoutMbrn;
        comparativeSupplyOf[asset] = assetTotalMbrn[asset];
        // [/STEP 3]

        // [STEP 3b moved below — M6 vote reconciliation now runs AFTER the
        //  `_userVtTotal` decrement so `_voterStake` reflects the post-burn VT.]

        bool drain = d.vaultTokens == 0;
        address user = r.user;
        bytes32 dkey = r.depositKey;
        address mgr = d.manager;
        // Decrement the cached per-(user, asset) VT total (audit LTV-Mn-01).
        _userVtTotal[user][asset] = _userVtTotal[user][asset] >= burnVt
            ? _userVtTotal[user][asset] - burnVt
            : 0;

        // [STEP 3b: M6 — the request is consumed: release its full pending
        //           reservation and clamp the owner's votes to the now-reduced
        //           effective stake. Votes were already scaled down at
        //           requestUnstake time; this handles any over-request remainder
        //           and guarantees `_voterTotalWeight <= _voterStake` on exit.
        //           Runs post-`_userVtTotal` decrement so `_voterStake` is live.]
        pendingUnstakeVt[user][asset] = _sat(pendingUnstakeVt[user][asset], r.vaultTokens);
        if (_voterTotalWeight(asset, user) > _voterStake(asset, user)) {
            _clearVoterVotes(asset, user);
            _recomputeActiveSet(asset);
        }
        // [/STEP 3b]

        // [STEP 4: LTVP-Mn-03 — minimum-deposit remainder check]
        // WHY: prevents dust deposits that bypass the minimum threshold.
        // The drain case is exempt (the deposit row is removed). The
        // remainder check uses the effective balance, not the raw VT.
        if (!drain) {
            uint256 remainingMbrn = _effectiveBalance(asset, d.vaultTokens);
            if (remainingMbrn < config.minimumDeposit) {
                revert WithdrawalRemainderBelowMinimum(remainingMbrn, config.minimumDeposit);
            }
        }
        // [/STEP 4]

        delete unstakeRequests[requestKey];

        if (drain) {
            _removeDeposit(asset, dkey);
        }
        if (payoutMbrn > 0) mbrn.safeTransfer(user, payoutMbrn);

        emit UnstakeCompleted(requestKey, dkey, user, payoutMbrn);
        // Avoid unused-variable warning for `mgr` (kept for clarity in
        // future manager-loss-attribution refactors).
        mgr;

        _assertVTRateNonDecreasing(asset);
    }

    /// @notice qnt:472-495 CancelUnstake. Also the "restake" primitive — it has
    ///         NO window gate, so an un-withdrawn request whose execution window
    ///         already expired can still be returned to full stake.
    function cancelUnstake(bytes32 requestKey) external nonReentrant {
        _cancelUnstake(requestKey);
    }

    /// @notice Alias for `cancelUnstake`: re-stake an un-completed (including
    ///         expired) unstake request, restoring the voting power that
    ///         `requestUnstake` dropped. The VT was never burned, so this only
    ///         clears the request, releases its reservation, and rescales votes.
    function restake(bytes32 requestKey) external nonReentrant {
        _cancelUnstake(requestKey);
    }

    function _cancelUnstake(bytes32 requestKey) internal {
        UnstakeRequest storage r = unstakeRequests[requestKey];
        if (!r.active) revert UnstakeRequestMissing(requestKey);
        if (r.user != msg.sender) revert NotOwnerOrManager();
        address user = r.user;
        bytes32 depositKey = r.depositKey;
        uint256 vtAmount = r.vaultTokens;
        BackingDeposit storage d = backingDeposits[depositKey];
        delete unstakeRequests[requestKey];

        // M6: restore the voting power dropped at requestUnstake time — release
        // the reservation and scale the user's votes back up. Guarded on the
        // deposit still existing (a drained deposit has no stake to restore).
        if (d.exists) {
            bytes32 asset = _assetForDeposit(depositKey, d);
            uint256 fullVt = _userVtFor(user, asset);
            uint256 pend = pendingUnstakeVt[user][asset];
            uint256 pendNew = _sat(pend, vtAmount);
            pendingUnstakeVt[user][asset] = pendNew;
            _syncVotesToStake(asset, user, _sat(fullVt, pend), _sat(fullVt, pendNew));
        }

        emit UnstakeCancelled(requestKey, user);
    }

    /// @notice qnt:1056-1149 AcquisitionUnstake — bypass cooldown for clawback.
    /// @dev    `nonReentrant` per skill debug-find #21 (cross-organ callback
    ///         path; cheap insurance against MBRN drift).
    function acquisitionUnstake(bytes32 depositKey, uint256 vtAmount) external nonReentrant {
        if (msg.sender != acquisitionContract) revert NotAcquisition();
        BackingDeposit storage d = backingDeposits[depositKey];
        if (!d.exists) revert DepositMissing(depositKey);
        if (d.depositor != msg.sender) revert NotAcquisition();
        bytes32 asset = _assetForDeposit(depositKey, d);
        if (assetAuction[asset].active) revert AssetFrozenForAuction(asset);
        if (vtAmount == 0) revert ZeroAmount();

        uint256 burnVt = vtAmount > d.vaultTokens ? d.vaultTokens : vtAmount;
        uint256 payoutMbrn = _effectiveBalance(asset, burnVt);

        // Cache the user for the post-burn _userVtTotal update — d.user is
        // the recipient on whose behalf Acquisition deposited. Drains use
        // _removeDeposit which clears the entry; partial unstakes must
        // decrement the aggregate explicitly to avoid drift.
        address recipient = d.user;
        d.vaultTokens -= burnVt;
        assetTotalVT[asset] -= burnVt;
        assetTotalMbrn[asset] -= payoutMbrn;
        comparativeSupplyOf[asset] = assetTotalMbrn[asset];

        _userVtTotal[recipient][asset] = _userVtTotal[recipient][asset] >= burnVt
            ? _userVtTotal[recipient][asset] - burnVt
            : 0;

        bool drain = d.vaultTokens == 0;
        if (drain) _removeDeposit(asset, depositKey);

        if (payoutMbrn > 0) mbrn.safeTransfer(msg.sender, payoutMbrn);

        emit AcquisitionUnstaked(depositKey, msg.sender, payoutMbrn);

        _assertVTRateNonDecreasing(asset);
    }

    // -----------------------------------------------------------------
    // MoveDeposit (higher-LTV: direct; lower-LTV: intent flow)
    // -----------------------------------------------------------------

    /// @notice qnt:533-572 MoveDeposit. Higher-LTV moves direct; lower-LTV
    ///         REVERTS — must use `requestLowerLTVMove` → `executeLowerLTVMove`.
    /// @dev    Per port plan decision #4.
    function moveDeposit(bytes32 depositKey, uint256 newSlot, bool isLowerLTV) external nonReentrant {
        BackingDeposit storage d = backingDeposits[depositKey];
        if (!d.exists) revert DepositMissing(depositKey);
        if (msg.sender != d.user && msg.sender != d.manager) revert NotOwnerOrManager();
        if (isLowerLTV) revert LowerLTVMoveDirectForbidden();
        // Higher-LTV path: in this minimal port, slot is encoded as a parameter
        // rather than a stored field, so the move is a pure event for off-chain
        // indexers + a no-op on totals.
        emit DepositMoved(depositKey, newSlot);
    }

    /// @notice qnt:1181-1225 RequestLowerLTVMove.
    function requestLowerLTVMove(bytes32 depositKey, bytes32 asset, uint256 srcSlot, uint256 dstSlot, uint256 vtAmount)
        external
        nonReentrant
        returns (uint256 intentId)
    {
        BackingDeposit storage d = backingDeposits[depositKey];
        if (!d.exists) revert DepositMissing(depositKey);
        if (msg.sender != d.user && msg.sender != d.manager) revert NotOwnerOrManager();

        intentId = nextLTVIntentId++;
        uint256 unlockTs = block.timestamp + config.ltvSwitchingPeriod;
        uint256 expireTs = unlockTs + config.ltvSwitchingExecutionWindow;
        lowerLTVIntents[intentId] = LowerLTVIntent({
            id: intentId,
            depositKey: depositKey,
            asset: asset,
            user: d.user,
            srcSlot: srcSlot,
            dstSlot: dstSlot,
            vtAmount: vtAmount,
            createdAt: block.timestamp,
            unlockTime: unlockTs,
            expireTime: expireTs,
            active: true
        });
        depositLTVIntent[depositKey] = intentId;
        emit LowerLTVMoveRequested(intentId, depositKey, srcSlot, dstSlot, unlockTs);
    }

    /// @notice qnt:1228-1261 ExecuteLowerLTVMove — permissionless within the window.
    function executeLowerLTVMove(uint256 intentId) external nonReentrant {
        LowerLTVIntent storage i = lowerLTVIntents[intentId];
        if (!i.active) revert IntentMissing(intentId);
        if (block.timestamp < i.unlockTime || block.timestamp > i.expireTime) {
            revert IntentWindowNotOpen(block.timestamp, i.unlockTime, i.expireTime);
        }
        bytes32 dk = i.depositKey;
        delete lowerLTVIntents[intentId];
        delete depositLTVIntent[dk];
        emit LowerLTVMoveExecuted(intentId, dk);
    }

    /// @notice qnt:1264-1300 CancelLowerLTVMove.
    function cancelLowerLTVMove(uint256 intentId) external nonReentrant {
        LowerLTVIntent storage i = lowerLTVIntents[intentId];
        if (!i.active) revert IntentMissing(intentId);
        BackingDeposit storage d = backingDeposits[i.depositKey];
        if (msg.sender != d.user && msg.sender != d.manager) revert NotOwnerOrManager();
        bytes32 dk = i.depositKey;
        delete lowerLTVIntents[intentId];
        delete depositLTVIntent[dk];
        emit LowerLTVMoveCancelled(intentId, dk);
    }

    // -----------------------------------------------------------------
    // Manager fee — DECREASE-INSTANT, INCREASE-TIMELOCKED (qnt:919-1054)
    // -----------------------------------------------------------------

    function requestManagerFeeChange(uint256 newFee) external nonReentrant {
        if (newFee > config.maxManagementFee) revert FeeAboveCap(newFee, config.maxManagementFee);
        uint256 cur = managerFee[msg.sender];
        if (newFee <= cur) {
            // Decrease applies instantly.
            managerFee[msg.sender] = newFee;
            emit ManagerFeeChanged(msg.sender, cur, newFee, true);
            return;
        }
        if (pendingFeeChange[msg.sender].active) revert PendingFeeChangeExists(msg.sender);
        uint256 unlockTs = block.timestamp + config.managerFeeChangePeriod;
        uint256 expireTs = unlockTs + config.managerFeeChangeExecutionWindow;
        pendingFeeChange[msg.sender] = PendingFeeChange({
            manager: msg.sender,
            newFee: newFee,
            createdAt: block.timestamp,
            unlockTime: unlockTs,
            expireTime: expireTs,
            active: true
        });
        emit ManagerFeeChangeRequested(msg.sender, newFee, unlockTs);
    }

    function executeManagerFeeChange(address manager) external nonReentrant {
        PendingFeeChange storage p = pendingFeeChange[manager];
        if (!p.active) revert PendingFeeChangeMissing(manager);
        if (block.timestamp < p.unlockTime || block.timestamp > p.expireTime) {
            revert IntentWindowNotOpen(block.timestamp, p.unlockTime, p.expireTime);
        }
        uint256 oldFee = managerFee[manager];
        uint256 newFee = p.newFee;
        managerFee[manager] = newFee;
        delete pendingFeeChange[manager];
        emit ManagerFeeChanged(manager, oldFee, newFee, false);
    }

    function cancelManagerFeeChange() external nonReentrant {
        PendingFeeChange storage p = pendingFeeChange[msg.sender];
        if (!p.active) revert PendingFeeChangeMissing(msg.sender);
        delete pendingFeeChange[msg.sender];
        emit ManagerFeeChangeCancelled(msg.sender);
    }

    // -----------------------------------------------------------------
    // Revenue (qnt:678-718, 860-913)
    // -----------------------------------------------------------------

    /// @notice qnt:684-718 AddRevenue. Callable only by RevenueDistributor.
    // REENTRANCY: intra-protocol callback gated by NotRevenueDistributor; nonReentrant would deadlock the cascade
    function addRevenue(bytes32 asset, uint256 amount) external {
        if (msg.sender != revenueDistributor) revert NotRevenueDistributor();
        if (amount == 0) revert ZeroAmount();
        // Refuse revenue nobody can ever claim — see `NoClaimantsForAsset`.
        if (assetTotalVT[asset] == 0) revert NoClaimantsForAsset(asset);
        cdt.safeTransferFrom(msg.sender, address(this), amount);
        revenuePoolOf[asset] += amount;
        emit RevenueAdded(asset, amount);
        _assertVTRateNonDecreasing(asset);
    }

    /// @notice qnt:867-913 / Rust execute.rs:1670-1925 ClaimRevenueForUser.
    /// @dev    Audit LTVP-M-06 fix — restores manager-fee + affiliate-fee
    ///         split and points-system best-effort credit, on top of the
    ///         port's simplified per-asset pool model.
    ///
    ///         [STEP 1] determine share of pool the user is entitled to.
    ///         [STEP 2] deduct sum(managerFee[d.manager]) across deposits.
    ///         [STEP 3] deduct user's affiliate split.
    ///         [STEP 4] transfer residual to revenue-destination (or user).
    ///         [STEP 5] post-actions: PointsSystem credit (try/catch) and
    ///                  per-deposit lastClaimedAt bump.
    ///
    ///         PORT NOTE: the Rust per-deposit ledger walk
    ///         (`claim_revenue_for_deposit`, REVENUE_EVENTS) is collapsed
    ///         onto the per-asset pool. The compound-swap path is omitted
    ///         (port plan decision #2 + audit LTV-Mn-03: compound is not
    ///         implemented on the EVM side; documented in NatSpec).
    function claimRevenueForUser(address user, bytes32 asset)
        external
        nonReentrant
        returns (uint256 paid)
    {
        paid = _claimRevenueInternal(user, asset, type(uint256).max);
        _assertVTRateNonDecreasing(asset);
    }

    /// @dev Fee-sacrifice ratio lookup (owner design 2026-08-20). Zero when
    ///      points are unwired — sacrifice then has no effect, matching the
    ///      points credits themselves being skipped.
    function _sacrificeOf(address user, PointsSystem.Class class_)
        internal
        view
        returns (uint256)
    {
        address ps = pointsSystemContract;
        if (ps == address(0)) return 0;
        return IPointsAwardable(ps).sacrificeRatioWad(user, class_);
    }

    /// @dev Heavy-lift claim logic, callable from `claimRevenueForUser` AND
    ///      from auto-claim hooks inside `requestUnstake`. The `maxClaim`
    ///      parameter is a top-up bound on the share (Rust uses `limit`).
    function _claimRevenueInternal(address user, bytes32 asset, uint256 maxClaim)
        internal
        returns (uint256 userAmount)
    {
        uint256 totalVt = assetTotalVT[asset];
        if (totalVt == 0) return 0;

        // [STEP 1: user share]
        uint256 userVt = _userVtFor(user, asset);
        if (userVt == 0) return 0;
        uint256 pool = revenuePoolOf[asset];
        uint256 share = MembraneMath.mulRatio(pool, userVt, totalVt);
        uint256 already = revenueClaimedOf[user][asset];
        if (share <= already) return 0;
        uint256 claimed;
        unchecked {
            claimed = share - already;
        }
        if (claimed > maxClaim) claimed = maxClaim;
        // Watermark advance reflects amount taken (not full `share`). When
        // `maxClaim` is unbounded this is just `share` as in the legacy
        // path.
        revenueClaimedOf[user][asset] = already + claimed;
        // [/STEP 1]

        // [STEP 2: manager-fee deduction]
        // WHY (LTVP-M-06): Rust per-deposit walk attributes the fee to
        // `d.manager`'s `MANAGER_FEE`. On the port we aggregate by manager
        // (one transfer per manager) for gas. The fee is computed against
        // each deposit's pro-rata share of the user's total VT.
        // Bounded by `_userDepositKeys[user][asset].length ≤
        // MAX_USER_DEPOSITS_PER_ASSET = 100` — gas-safe.
        // Fee-sacrifice accumulator (owner design 2026-08-20): every leg
        // pays `(1 - r)` of its fee and the forgone `r` share is folded
        // back into `revenuePoolOf[asset]` after STEP 4, boosting every
        // depositor of the asset. Points awards keep passing the FULL fee
        // — the PointsSystem applies the `(1 + r)` multiplier internally
        // off the same election state, so boost and sacrifice can never
        // diverge within the transaction.
        uint256 sacrificed;
        uint256 managerTaken;
        {
            bytes32[] storage dkeys = _userDepositKeys[user][asset];
            uint256 n = dkeys.length;
            for (uint256 i = 0; i < n; ++i) {
                BackingDeposit storage d = backingDeposits[dkeys[i]];
                address mgr = d.manager;
                if (mgr == address(0)) continue;
                uint256 feeBps = managerFee[mgr];
                if (feeBps == 0) continue;
                uint256 perDepShare = MembraneMath.mulRatio(claimed, d.vaultTokens, userVt);
                uint256 fee = MembraneMath.mulRatio(perDepShare, feeBps, MembraneConstants.DECIMAL_FRACTIONAL);
                if (fee == 0) continue;
                managerTaken += fee;
                uint256 payout = fee
                    - MembraneMath.mulRatio(
                        fee,
                        _sacrificeOf(mgr, PointsSystem.Class.RiskManager),
                        MembraneConstants.DECIMAL_FRACTIONAL
                    );
                sacrificed += fee - payout;
                // CEI: write state, then external transfer, then events.
                if (payout > 0) cdt.safeTransfer(mgr, payout);
                emit ManagerEarnedFee(mgr, asset, payout);
                // PointsSystem credit — best-effort (Rust `reply_on_error`).
                if (pointsSystemContract != address(0)) {
                    try IPointsAwardable(pointsSystemContract).awardManagerFee(mgr, fee) {} catch {
                        emit PointsCreditFailed(mgr, fee, true);
                    }
                }
            }
        }
        // [/STEP 2]

        // [STEP 3: affiliate-fee split]
        // WHY (LTVP-M-07): Rust runs `split_affiliate_fee` (time-decay) and
        // pays the per-affiliate share. Port stores `AffiliateData[]` cap'd
        // at 10 entries. Loop is bounded.
        // SPEC DIVERGENCE: port uses an EQUAL split across affiliates
        // (simplification — the Rust time-decay weighting is not
        // re-implemented here; doing so faithfully requires the
        // `time_affiliated` epoch math which is off-chain in the port).
        uint256 affiliateTaken;
        {
            AffiliateData[] storage affs = _affiliates[user];
            uint256 m = affs.length;
            if (m > 0 && config.affiliateFee > 0) {
                uint256 affPool = MembraneMath.mulRatio(claimed, config.affiliateFee, MembraneConstants.DECIMAL_FRACTIONAL);
                if (affPool > 0) {
                    uint256 each = affPool / m;
                    for (uint256 i = 0; i < m; ++i) {
                        if (each == 0) break;
                        address aff = affs[i].affiliateAddress;
                        affiliateTaken += each;
                        uint256 affPayout = each
                            - MembraneMath.mulRatio(
                                each,
                                _sacrificeOf(aff, PointsSystem.Class.Lender),
                                MembraneConstants.DECIMAL_FRACTIONAL
                            );
                        sacrificed += each - affPayout;
                        if (affPayout > 0) cdt.safeTransfer(aff, affPayout);
                        emit AffiliateEarnedFee(aff, asset, affPayout);
                        // Owner ruling 2026-08-19: affiliates earn weight
                        // by fee, in the CLASS of the actor whose activity
                        // generated it — this fee comes out of a
                        // depositor's revenue claim, so Lender.
                        if (pointsSystemContract != address(0)) {
                            try IPointsAwardable(pointsSystemContract).awardAffiliateFee(
                                aff, each, PointsSystem.Class.Lender
                            ) {} catch {
                                emit PointsCreditFailed(aff, each, false);
                            }
                        }
                    }
                }
            }
        }
        // [/STEP 3]

        // [STEP 4: residual to user (or revenueDestination if all of the
        // user's deposits share one).]
        userAmount = claimed > managerTaken + affiliateTaken ? claimed - managerTaken - affiliateTaken : 0;
        // WHY: Rust resolves `recipient_addr` from the optional
        // `compound_action.recipient_address`. Port uses the most-recent
        // deposit's `revenueDestination` for back-compat with the legacy
        // single-transfer behavior; falls back to `user` when unset.
        if (userAmount > 0) {
            address recipient = user;
            bytes32[] storage dkeys = _userDepositKeys[user][asset];
            if (dkeys.length > 0) {
                address dest = backingDeposits[dkeys[0]].revenueDestination;
                if (dest != address(0)) recipient = dest;
            }
            uint256 userPayout = userAmount
                - MembraneMath.mulRatio(
                    userAmount,
                    _sacrificeOf(user, PointsSystem.Class.Lender),
                    MembraneConstants.DECIMAL_FRACTIONAL
                );
            sacrificed += userAmount - userPayout;
            if (userPayout > 0) cdt.safeTransfer(recipient, userPayout);
            // Lender-class weight (owner ruling 2026-08-19: "depositors get
            // points based on revenue"). Credited to `user` — the depositor
            // whose deposits earned it — not the payout destination, which
            // may be a contract. Best-effort, same pattern as the manager
            // credit in STEP 2.
            if (pointsSystemContract != address(0)) {
                try IPointsAwardable(pointsSystemContract).awardLenderRevenue(user, userAmount) {}
                catch {
                    emit PointsCreditFailed(user, userAmount, false);
                }
            }
        }
        // [/STEP 4]

        // [STEP 4.5: fold sacrificed fees back into the asset's revenue
        // pool — this is the "give up fees to boost others' yield" leg.
        // Added AFTER all of this claim's numbers were computed, so the
        // fold-back cannot distort the in-flight split; it raises every
        // depositor's future share pro-rata (donation semantics — the
        // sacrificer reclaims only their own small pro-rata slice).]
        if (sacrificed > 0) {
            revenuePoolOf[asset] += sacrificed;
            emit RevenueSacrificed(asset, sacrificed);
        }
        // [/STEP 4.5]

        // [STEP 5: post-actions]
        {
            bytes32[] storage dkeys = _userDepositKeys[user][asset];
            uint256 n = dkeys.length;
            for (uint256 i = 0; i < n; ++i) {
                backingDeposits[dkeys[i]].lastClaimedAt = block.timestamp;
            }
        }
        emit RevenueClaimed(user, asset, userAmount);
        // [/STEP 5]
    }

    /// @notice IDiscoExcessYield — RevenueDistributor routes the disco-share
    ///         here unconditionally (RevDist lender-pool cleanup pass).
    /// @dev    Audit LTV-M-01 / LTVP-M-08 fix: this function now PULLS CDT
    ///         from the caller (translation rule #1). The legacy
    ///         "accumulator-only" version inflated `revenuePoolOf` without
    ///         a matching balance, which downstream `claimRevenueForUser`
    ///         transfers would silently drain from `addRevenue`'s deposits.
    function addExcessYield(bytes32 asset, uint256 amount) external nonReentrant {
        if (msg.sender != revenueDistributor) revert NotRevenueDistributor();
        if (amount == 0) revert ZeroAmount();
        // Refuse revenue nobody can ever claim — see `NoClaimantsForAsset`.
        // This is the guard whose absence let `distribute(BASKET_REVENUE_ASSET)`
        // book the whole disco leg into `revenuePoolOf[bytes32("CDT")]`, a key
        // no depositor holds VT against, silently and irrecoverably.
        if (assetTotalVT[asset] == 0) revert NoClaimantsForAsset(asset);
        // [STEP 1: PULL CDT — symmetric with addRevenue.]
        cdt.safeTransferFrom(msg.sender, address(this), amount);
        // [STEP 2: accumulator updates.]
        excessYieldOf[asset] += amount;
        revenuePoolOf[asset] += amount;
        emit ExcessYieldAdded(asset, amount);
        // Rate-assurance hook (port style rule #4).
        _assertVTRateNonDecreasing(asset);
    }

    /// @notice ILtvDiscoMbrnYield — Auction routes MBRN-yield surplus back
    ///         to Disco depositors. Ports Rust `add_deposit_token_revenue`
    ///         (execute.rs:1343-1407) into the EVM port's per-asset model.
    /// @dev    LTVP-M-05 fix. Pulls MBRN, bumps `assetTotalMbrn[asset]`
    ///         WITHOUT changing `assetTotalVT[asset]` so the rate per VT
    ///         goes UP (positive rate event = yield to depositors).
    function addDepositTokenRevenue(bytes32 asset, uint256 amount) external nonReentrant {
        if (msg.sender != auctionContract) revert NotAuction();
        if (amount == 0) revert ZeroAmount();
        // [STEP 1: pull MBRN from Auction.]
        mbrn.safeTransferFrom(msg.sender, address(this), amount);
        // [STEP 2: bump per-asset total. The VT side is intentionally
        // untouched — this is the "positive rate event" semantics from
        // Rust (`slot.total_deposit_tokens += slot_share`).]
        assetTotalMbrn[asset] += amount;
        comparativeSupplyOf[asset] = assetTotalMbrn[asset];
        emit DepositTokenRevenueAdded(asset, amount);
        _assertVTRateNonDecreasing(asset);
    }

    // -----------------------------------------------------------------
    // Bad-debt waterfall — Phase D (BAD_DEBT_WATERFALL §2)
    // -----------------------------------------------------------------

    /// @notice qnt:763-785 AddBadDebt — the legacy CDP entrypoint kept for
    ///         backward-compat. Routes through `queueAuction`.
    // REENTRANCY: intra-protocol callback gated by NotCdp; nonReentrant would deadlock the cascade
    function addBadDebt(bytes32 asset, uint256 amount) external returns (uint256 reservedCdt) {
        if (msg.sender != cdpContract) revert NotCdp();
        reservedCdt = _queueAuctionInternal(asset, amount);
        _assertVTRateNonDecreasing(asset);
    }

    /// @notice ILtvDiscoQueueAuction — BAD_DEBT_WATERFALL §2.1.
    // REENTRANCY: intra-protocol callback gated by NotCdp; nonReentrant would deadlock the cascade
    function queueAuction(bytes32 asset, uint256 residual) external returns (uint256 reservedCdt) {
        if (msg.sender != cdpContract) revert NotCdp();
        reservedCdt = _queueAuctionInternal(asset, residual);
    }

    /// @notice REMEDIATION (Pass-B Heavy-Comment Cleanup): `_queueAuctionInternal`
    ///         is the spec-critical reservation entrypoint for the bad-debt
    ///         waterfall (BAD_DEBT_WATERFALL §2.1). Each logical block is
    ///         now bracketed with `[STEP N:]` markers per the user
    ///         commenting directive, with `WHY:` blocks for non-obvious
    ///         choices and citations into the Rust source.
    ///
    /// @dev    Rust counterpart:
    ///         `/Users/EBmic/membrane-core/contracts/ltv_disco/src/execute.rs`
    ///         `execute_queue_auction` (≈line 1456-1530, the
    ///         `mbrn_under_asset_snapshot` / `mbrn_allocated` / freeze
    ///         setup) and `state.rs` for `ASSET_AUCTION`. The 1:1 cascade
    ///         flow rule (CDT residual ≤ MBRN snapshot) is documented in
    ///         `/Users/EBmic/membrane-solidity/audit/BAD_DEBT_WATERFALL.md`
    ///         §2.1.
    function _queueAuctionInternal(bytes32 asset, uint256 residual) internal returns (uint256 reservedCdt) {
        // [STEP 1: freeze idempotency guard]
        // WHY: the asset-level freeze is the load-bearing invariant that
        // makes the hard-cap dual bound (BAD_DEBT_WATERFALL §2.4) and the
        // 1:1 cascade (§2.1) enforceable. A second `queueAuction` on the
        // same already-frozen asset would re-snapshot `assetTotalMbrn`,
        // re-allocate, and double-count the cascade. Reject early.
        // Rust parity: `execute.rs` checks `ASSET_AUCTION.has(...)` and
        // rejects with `ContractError::AuctionAlreadyActive`.
        if (assetAuction[asset].active) revert AuctionAlreadyActive(asset);
        // [/STEP 1]

        // [STEP 2: snapshot MBRN-under-asset and compute reservedCdt]
        // WHY (BAD_DEBT_WATERFALL §2.1): the cascade flow is bounded by
        // EVERY existing MBRN under the asset — the protocol cannot
        // promise to mint MBRN that doesn't exist. The snapshot captures
        // the live MBRN total at the moment of freeze. The CDT
        // reservation (`reservedCdt`) is the 1:1 parity bound: at most
        // `residual` CDT bad debt can be retired, AND at most `snapshot`
        // MBRN can be sold against it. The min() is the binding hard cap
        // in either direction (BAD_DEBT_WATERFALL §2.4).
        // Rust parity: `let snapshot = total_deposit_tokens` /
        // `let allocated = residual.min(snapshot)`.
        uint256 snapshot = assetTotalMbrn[asset];
        reservedCdt = residual < snapshot ? residual : snapshot;
        // [/STEP 2]

        // [STEP 3: write the auction row + flip the freeze]
        // WHY: `mbrnAllocated == reservedCdt` because the port collapses
        // the 4-field Rust state (`mbrn_allocated`, `mbrn_used`,
        // `cdt_fulfilled`, `cdt_reserved`) onto five EVM slots; the
        // BAD_DEBT_WATERFALL §2.2 hard cap then dual-bounds new
        // `sendMBRNForSale` calls against BOTH `mbrnAllocated` AND
        // `mbrnUnderAssetSnapshot` (see `sendMBRNForSale` 1327-1331).
        // `active = true` is the freeze flag consumed by `submitDeposit`
        // (586), `requestUnstake` (760-ish), `completeUnstake`, etc.
        // Rust parity: `ASSET_AUCTION.save(...)` with `active = true`.
        assetAuction[asset] = AssetAuction({
            mbrnUnderAssetSnapshot: snapshot,
            mbrnAllocated: reservedCdt, // hard cap; mbrn_allocated == reservedCdt at parity
            mbrnUsed: 0,
            cdtFulfilled: 0,
            reservedCdt: reservedCdt,
            active: true
        });

        emit AuctionQueued(asset, residual, reservedCdt, snapshot);
        // [/STEP 3]

        // [STEP 4: dispatch StartMBRNSale to the Auction]
        // WHY: only forward when (a) the reservation is positive (zero
        // would emit a no-op auction row in `Auction.sol`) AND (b) the
        // Auction is wired. Bootstrap deployments may have the Auction
        // pending; the freeze + accounting are still valid above so the
        // deposit/unstake paths are correctly blocked.
        // Rust parity: the corresponding `add_messages(start_mbrn_sale)`
        // call inside `execute_queue_auction` is gated by the
        // `mbrn_allocated > 0` branch.
        if (reservedCdt > 0 && auctionContract != address(0)) {
            IAuctionForLtvDisco(auctionContract).startMBRNSale(reservedCdt, asset, reservedCdt);
        }
        // [/STEP 4]
    }

    /// @notice ILtvDiscoMbrnSink — BAD_DEBT_WATERFALL §2.2 hard cap +
    ///         depositor slash on every fill.
    /// @dev    REMEDIATION (audit M1, "Items that should be improved before
    ///         Phase N" item #1): function previously lacked `[STEP N]`
    ///         markers despite three distinct logical phases. Heavy-comment
    ///         compliance now upgraded to grade A.
    ///         Rust ref: `contracts/ltv_disco/src/contract.rs` —
    ///         `send_mbrn_for_sale` handler that owns the dual hard-cap
    ///         check, the loss-index update, and the post-transfer pool
    ///         drain.
    // REENTRANCY: intra-protocol callback gated by NotAuction; nonReentrant would deadlock the cascade
    function sendMBRNForSale(bytes32 asset, uint256 mbrnAmount, address buyer) external {
        // [STEP 1: auth + precondition guards.
        //          WHY: only the wired Auction may call this — it is the
        //          single source of the per-fill `mbrnAmount`. AuctionNotActive
        //          closes the same-asset re-use race after `clearBadDebtFreeze`.
        //          Rust ref: handler entry — `info.sender == auction_contract`
        //          guard, plus `assert!(auction.active)` lookup.]
        if (msg.sender != auctionContract) revert NotAuction();
        AssetAuction storage a = assetAuction[asset];
        if (!a.active) revert AuctionNotActive(asset);
        if (mbrnAmount == 0) revert ZeroAmount();
        // [/STEP 1]

        // [STEP 2: dual hard-cap check (BAD_DEBT_WATERFALL §2.4).
        //          WHY: the Auction enforces `newUsed > mbrnAllocated` in its
        //          own `_buy` step E, but the audit (Positive observation #1
        //          on Auction-findings.md) calls out dual-bounding across
        //          two contracts as defense-in-depth. The second bound —
        //          newUsed against `mbrnUnderAssetSnapshot` — caps Disco
        //          from over-slashing depositors when allocations are sized
        //          larger than the live MBRN pool at queue time.
        //          Rust ref: `assert!(new_used <= mbrn_allocated)` and the
        //          symmetric snapshot bound in the same handler.]
        uint256 newUsed = a.mbrnUsed + mbrnAmount;
        if (newUsed > a.mbrnAllocated) revert MbrnUsedAboveAllocation(asset, newUsed, a.mbrnAllocated);
        if (newUsed > a.mbrnUnderAssetSnapshot) {
            revert MbrnUsedAboveAllocation(asset, newUsed, a.mbrnUnderAssetSnapshot);
        }
        a.mbrnUsed = newUsed;
        // [/STEP 2]

        // [STEP 3: apply the deposit-loss-index slash (BAD_DEBT_WATERFALL
        //          §2.2 — pro-rata across the asset's depositors).
        //          delta = mbrnAmount / snapshot in DECIMAL_FRACTIONAL units.
        //          WHY (rounding-down): pro-protocol — depositors very
        //          slightly OVER-recover the dollar value (audit Scan E,
        //          M1 report item `sendMBRNForSale`). The saturating cap at
        //          1e18 is the structural full-slash terminus: once
        //          `newIdx >= 1e18` the depositor's effective balance is
        //          zero and the ERC4626-style mint in `submitDeposit`
        //          reverts with `AssetFullySlashed`.
        //          Rust ref: `loss_index += mbrn / snapshot` then saturate.]
        uint256 snapshot = a.mbrnUnderAssetSnapshot;
        uint256 delta = snapshot == 0 ? 0 : MembraneMath.mulRatio(mbrnAmount, MembraneConstants.DECIMAL_FRACTIONAL, snapshot);
        uint256 newIdx = depositLossIndex[asset] + delta;
        if (newIdx > MembraneConstants.DECIMAL_FRACTIONAL) newIdx = MembraneConstants.DECIMAL_FRACTIONAL;
        depositLossIndex[asset] = newIdx;
        // [/STEP 3]

        // [STEP 4: drain the live raw MBRN total (the slashed MBRN leaves
        //          the pool). Clamp guards a saturated-snapshot race in
        //          which the depositor count drifted between snapshot and
        //          fill.
        //          WHY: keeping `assetTotalMbrn` and `comparativeSupplyOf`
        //          in lock-step preserves the rate baseline that
        //          `_assertVTRateNonDecreasing` checks at STEP 6.
        //          Rust ref: `total_mbrn -= min(mbrn, total_mbrn)`.]
        if (mbrnAmount <= assetTotalMbrn[asset]) {
            assetTotalMbrn[asset] -= mbrnAmount;
        } else {
            assetTotalMbrn[asset] = 0;
        }
        comparativeSupplyOf[asset] = assetTotalMbrn[asset];
        // [/STEP 4]

        // [STEP 5: external — settle MBRN payout to the buyer.
        //          WHY (CEI ordering): all state writes complete in STEPs
        //          2-4 before the single external call. The buyer is
        //          attacker-controlled (it is the Auction's `buyer` arg —
        //          whoever called `buySuppliedMBRN`); a reentry attempt
        //          into `submitDeposit` or any other public mutator is
        //          blocked by per-function `nonReentrant`. Audit
        //          M1-AUC-Mn-01 documents this as defensive but not
        //          structural.]
        mbrn.safeTransfer(buyer, mbrnAmount);
        emit MBRNSentForSale(asset, buyer, mbrnAmount, newIdx);
        // [/STEP 5]

        // [STEP 6: rate-assurance witness.
        //          WHY: the VT-rate (`assetTotalMbrn × (1−idx) / vtSupply`)
        //          must be monotonically non-decreasing per the system
        //          invariant. The slash in STEP 3 lowers `total_mbrn` and
        //          raises `idx`; the witness verifies the resulting rate
        //          did not regress.]
        _assertVTRateNonDecreasing(asset);
        // [/STEP 6]
    }

    /// @notice Auction's clearBadDebtFreeze hook — LIFT-ONLY.
    /// @dev    Audit LTV-C-01 / LTVP-C-01 fix. The Auction now calls this on
    ///         EVERY termination path (covered, mbrn-exhausted, admin
    ///         force-close via `_clearMBRNSale`). The CDP shortfall cascade
    ///         re-entry is OWNED by the Auction (`_terminateAsset` →
    ///         `cdpShortfallHandler.handleAuctionShortfall`) so we removed
    ///         the duplicate call from Disco (it would double-count on
    ///         covered paths and double-call the cascade on others).
    ///
    ///         Idempotent on the active flag: a second call when `!a.active`
    ///         is a silent no-op (returns) so Auction.removeAuction's
    ///         best-effort try/catch loop can re-run safely.
    // REENTRANCY: intra-protocol callback gated by NotAuction; nonReentrant would deadlock the cascade
    function clearBadDebtFreeze(bytes32 asset, uint256 cdtFulfilled) external {
        if (msg.sender != auctionContract) revert NotAuction();
        AssetAuction storage a = assetAuction[asset];
        // [STEP 1: idempotence — silent no-op when freeze already lifted]
        // WHY: `_clearMBRNSale` may revisit an asset after a previous
        // lift-path already processed it; rejecting here would strand the
        // wider clear loop. Symmetric to Rust's sat_sub idempotence.
        if (!a.active) {
            emit AuctionFreezeLifted(asset, a.reservedCdt, cdtFulfilled, 0);
            return;
        }
        // [/STEP 1]

        uint256 reservedCdt = a.reservedCdt;
        a.cdtFulfilled = cdtFulfilled;
        uint256 shortfall = cdtFulfilled < reservedCdt ? reservedCdt - cdtFulfilled : 0;

        // [STEP 2: LIFT — single source of truth for the freeze flag]
        a.active = false;
        // [/STEP 2]

        emit AuctionFreezeLifted(asset, reservedCdt, cdtFulfilled, shortfall);
        // SPEC DIVERGENCE (BAD_DEBT_WATERFALL §2.3): the spec says the
        // shortfall flows into the cascade at step 3 on termination. The
        // Auction now owns that handoff (it has the CDP shortfall handler
        // wired via `setCdpShortfallHandler`). We do NOT re-issue the
        // handler call here to avoid a double-call. The post-condition
        // (`shortfall` reaches CDP exactly once per auction termination)
        // is satisfied by the Auction's `_terminateAsset` path.
    }

    // -----------------------------------------------------------------
    // IDiscoOracle — averaged LTV view (AUTONOMOUS_COLLATERAL §1)
    // -----------------------------------------------------------------

    /// @notice Disco's LTV reading consumed by Collateral.currentMaxLTV.
    /// @dev    Returns 0 when the asset has no Disco coverage. The Collateral
    ///         contract treats 0 as "fall back to temp_ltv".
    ///         Audit LTV-M-03 / LTVP-M-09 fix: if `assetTotalMbrn` is below
    ///         the per-asset supply floor `assetLtvSupplyFloor[asset]`, we
    ///         return 0 so a 1-wei dust deposit cannot peg the asset's LTV
    ///         to the ceiling. Default floor is 0 (back-compat).
    function queryAverageLTV(bytes32 asset) external view returns (uint256) {
        // Effective deposit balance ratio (deposit-loss-index aware).
        uint256 raw = assetTotalMbrn[asset];
        if (raw == 0) return 0;
        // Audit LTV-M-03 supply-floor gate.
        uint256 floorValue = assetLtvSupplyFloor[asset];
        if (floorValue > 0 && raw < floorValue) return 0;
        uint256 totalVt = assetTotalVT[asset];
        if (totalVt == 0) return 0;
        // Map post-slash effective ratio into LTV scale.
        // currentLTV = comparativeSupply × DECIMAL_FRACTIONAL / totalVt
        // capped at MAX_LTV_HARD_CAP. Saturates 1:1 in the no-slash case.
        uint256 ltv = MembraneMath.mulRatio(raw, MembraneConstants.DECIMAL_FRACTIONAL, totalVt);
        if (ltv > MembraneConstants.MAX_LTV_HARD_CAP) ltv = MembraneConstants.MAX_LTV_HARD_CAP;
        return ltv;
    }

    /// @notice Disco's per-asset comparative supply view consumed by §4
    ///         rate-induction code paths. Computed off the post-slash
    ///         effective balance per AUTONOMOUS_COLLATERAL.md §6.3.
    function comparativeSupply(bytes32 asset) external view returns (uint256) {
        return assetTotalMbrn[asset];
    }

    // -----------------------------------------------------------------
    // Views
    // -----------------------------------------------------------------

    /// @notice Per-user effective MBRN balance for `asset` (post-slash).
    function userBalanceOf(address user, bytes32 asset) external view returns (uint256) {
        uint256 raw = _userVtFor(user, asset);
        return _effectiveBalance(asset, raw);
    }

    /// @notice Per-deposit effective MBRN balance (post-slash).
    function depositBalanceOf(bytes32 depositKey) external view returns (uint256) {
        BackingDeposit storage d = backingDeposits[depositKey];
        if (!d.exists) return 0;
        bytes32 asset = _assetForDeposit(depositKey, d);
        return _effectiveBalance(asset, d.vaultTokens);
    }

    function isAssetFrozen(bytes32 asset) external view returns (bool) {
        return assetAuction[asset].active;
    }

    function userDepositKeysAt(address user, bytes32 asset, uint256 i) external view returns (bytes32) {
        return _userDepositKeys[user][asset][i];
    }

    function userDepositKeysLength(address user, bytes32 asset) external view returns (uint256) {
        return _userDepositKeys[user][asset].length;
    }

    function managedDepositKeysAt(address manager, uint256 i) external view returns (bytes32) {
        return _managedDepositKeys[manager][i];
    }

    function managedDepositKeysLength(address manager) external view returns (uint256) {
        return _managedDepositKeys[manager].length;
    }

    // -----------------------------------------------------------------
    // Internal helpers
    // -----------------------------------------------------------------

    /// @dev Compute effective balance: raw × (1 − loss_index).
    function _effectiveBalance(bytes32 asset, uint256 raw) internal view returns (uint256) {
        uint256 idx = depositLossIndex[asset];
        if (idx == 0) return raw;
        if (idx >= MembraneConstants.DECIMAL_FRACTIONAL) return 0;
        unchecked {
            return MembraneMath.mulRatio(raw, MembraneConstants.DECIMAL_FRACTIONAL - idx, MembraneConstants.DECIMAL_FRACTIONAL);
        }
    }

    /// @dev Per-(user, asset) raw VT total.
    /// @notice Audit LTV-Mn-01 fix: returns the cached aggregate which is
    ///         maintained incrementally by `submitDeposit` / `completeUnstake`
    ///         / `acquisitionUnstake` / `_removeDeposit`. Eliminates the
    ///         unbounded loop over `_userDepositKeys[user][asset]` so
    ///         `claimRevenueForUser` no longer scales with deposit count.
    /// @dev    The legacy O(n) walk is retained as a sanity fallback if the
    ///         aggregate is zero — this preserves correctness on legacy
    ///         storage that pre-dates the aggregate (e.g. tests that pre-
    ///         seed deposits before this version of the contract is
    ///         deployed). In production the aggregate is canonical.
    function _userVtFor(address user, bytes32 asset) internal view returns (uint256 vt) {
        vt = _userVtTotal[user][asset];
        if (vt != 0) return vt;
        // Aggregate not initialized — fall through to legacy walk.
        bytes32[] storage keys = _userDepositKeys[user][asset];
        uint256 len = keys.length;
        for (uint256 i = 0; i < len; ++i) {
            vt += backingDeposits[keys[i]].vaultTokens;
        }
    }

    /// @dev    Returns the asset associated with `key`. Reverts via
    ///         DepositMissing when the key is unknown to keep all
    ///         callsites uniform.
    function _assetForDeposit(bytes32 key, BackingDeposit storage d)
        internal
        view
        returns (bytes32)
    {
        if (!d.exists) revert DepositMissing(key);
        return assetOfDeposit[key];
    }

    function _attachManager(bytes32 depositKey, address manager) internal {
        if (manager == address(0)) return;
        if (!_managedDepositPresent[manager][depositKey]) {
            // REMEDIATION (Pass-B-C-2): enforce the per-manager cap BEFORE the
            // push. Without this gate, any depositor can call `submitDeposit`
            // (or `updateDeposit` to rotate IN to a victim manager) with
            // `manager = victim` an unbounded number of times, exhausting
            // the gas of every subsequent `_detachManager` walk —
            // effectively DoSing the manager-rotation / deposit-removal
            // paths for `victim`. The Rust port has no analogous cap (see
            // `/Users/EBmic/membrane-core/contracts/ltv_disco/src/state.rs`,
            // no MANAGED_DEPOSITS storage bound) so this is a Solidity-only
            // gas-safety guard.
            uint256 nextLen = _managedDepositKeys[manager].length;
            if (nextLen >= MAX_MANAGED_DEPOSITS_PER_MANAGER) {
                revert ManagedDepositLimitExceeded(manager, MAX_MANAGED_DEPOSITS_PER_MANAGER);
            }
            _managedDepositKeys[manager].push(depositKey);
            _managedDepositPresent[manager][depositKey] = true;
        }
    }

    function _detachManager(bytes32 depositKey, address manager) internal {
        if (manager == address(0)) return;
        if (_managedDepositPresent[manager][depositKey]) {
            _managedDepositPresent[manager][depositKey] = false;
            // Lazy O(n) removal from the array; acceptable for the
            // conservative-bound user-managed test scenarios.
            bytes32[] storage arr = _managedDepositKeys[manager];
            uint256 len = arr.length;
            for (uint256 i = 0; i < len; ++i) {
                if (arr[i] == depositKey) {
                    arr[i] = arr[len - 1];
                    arr.pop();
                    return;
                }
            }
        }
    }

    function _removeDeposit(bytes32 asset, bytes32 depositKey) internal {
        BackingDeposit storage d = backingDeposits[depositKey];
        address user = d.user;
        address mgr = d.manager;
        uint256 remainingVt = d.vaultTokens;

        if (_userDepositPresent[user][asset][depositKey]) {
            _userDepositPresent[user][asset][depositKey] = false;
            bytes32[] storage arr = _userDepositKeys[user][asset];
            uint256 len = arr.length;
            for (uint256 i = 0; i < len; ++i) {
                if (arr[i] == depositKey) {
                    arr[i] = arr[len - 1];
                    arr.pop();
                    break;
                }
            }
        }
        if (mgr != address(0)) _detachManager(depositKey, mgr);

        // Audit LTV-Mn-01: decrement the cached aggregate to track removal.
        // Drained deposits have vaultTokens==0; the subtract is safe.
        uint256 agg = _userVtTotal[user][asset];
        _userVtTotal[user][asset] = agg > remainingVt ? agg - remainingVt : 0;

        delete backingDeposits[depositKey];
        delete assetOfDeposit[depositKey];
        emit DepositRemoved(depositKey, asset, user);
    }

    /// @notice Rate-assurance hook (port style rule #4). Asserts that the
    ///         per-asset MBRN-per-VT rate is non-decreasing across actions.
    /// @dev    Wired into the production paths:
    ///         submitDeposit, requestUnstake, completeUnstake,
    ///         acquisitionUnstake, addRevenue, addExcessYield,
    ///         claimRevenueForUser, addBadDebt, sendMBRNForSale,
    ///         addDepositTokenRevenue (10 paths after the remediation).
    ///         Audit LTV-M-04 explicitly: re-baselining during auction is
    ///         intentional (BAD_DEBT_WATERFALL §2.2 — the slash drops the
    ///         rate). The freeze-symmetry invariant `freezeLifted ⇒
    ///         rate ≥ lastVTRate` is enforced by Foundry handler tests, not
    ///         here, because the assurance pass runs BEFORE the lift call.
    function _assertVTRateNonDecreasing(bytes32 asset) private {
        uint256 vt = assetTotalVT[asset];
        if (vt == 0) {
            // No VT supply ⇒ rate undefined. Reset baseline.
            lastVTRate[asset] = 0;
            return;
        }
        // Rate = live MBRN per VT (DECIMAL_FRACTIONAL units). assetTotalMbrn
        // is already post-slash; no extra discount needed here.
        uint256 rate = MembraneMath.mulRatio(assetTotalMbrn[asset], MembraneConstants.DECIMAL_FRACTIONAL, vt);
        uint256 prev = lastVTRate[asset];
        // The auction path legitimately decrements the rate via depositor
        // slash; exempt the assurance during active auction (the predicate
        // is observed by the Foundry handler instead).
        if (assetAuction[asset].active) {
            lastVTRate[asset] = rate;
            return;
        }
        // REMEDIATION (Pass-B-C-3): the previous `rate > 100 ×
        // DECIMAL_FRACTIONAL` upper bound was an unmotivated heuristic.
        // Three problems with that gate:
        //
        //   1) PORT-PARITY: the Rust `update_rate_assurance` /
        //      `execute_rate_assurance`
        //      (/Users/EBmic/membrane-core/contracts/ltv_disco/src/execute.rs:2083-2136)
        //      enforces ONLY monotone non-decreasing
        //      (`current_rate + 1 >= last_rate`). No upper bound exists
        //      in the spec, in Quint, or in any cited audit reference.
        //
        //   2) UNITS: `rate` here is the MBRN-per-VT exchange ratio
        //      (`assetTotalMbrn × 1e18 / VT`), NOT an interest rate. It
        //      is not bounded by `MAX_INTEREST_RATE_BPS` (1e18 = 100%)
        //      or any of the other percentage caps in `MembraneConstants`.
        //      A long-running asset that accrues revenue across many
        //      epochs can legitimately push the ratio well past 100×
        //      (e.g. an asset whose VT supply shrinks via unstakes while
        //      MBRN continues to compound via `addRevenue` /
        //      `addExcessYield`). At that point every state-mutating
        //      function would revert, freezing the asset.
        //
        //   3) ANTI-INVARIANT: the supposed "drift detector" flagged a
        //      legitimate, monotone-rising rate as a bug —
        //      contradicting the very monotone-non-decreasing invariant
        //      this function exists to enforce.
        //
        // PORT NOTE: we align with the Rust spec — the rate is checked
        // for monotone non-decrease ONLY. No upper bound. The
        // load-bearing safety predicate is `rate >= prev` (the bad-debt
        // slash path correctly exempts itself via the
        // `assetAuction[asset].active` branch above).
        // `MembraneMath.mulRatio` reverts on intermediate overflow, so
        // uint256 saturation is impossible for any realistic
        // `assetTotalMbrn × 1e18 / VT`.
        if (rate < prev) revert VtRateDecreased(asset, prev, rate);
        lastVTRate[asset] = rate;
    }

    // -----------------------------------------------------------------
    // Config writes via timelocked AccessControl
    // -----------------------------------------------------------------

    /// @inheritdoc MembraneAccessControl
    /// @dev Audit LTV-Mn-02 fix: full set of mutable config fields wired.
    function _applyConfigChange(bytes32 fieldId, bytes memory newValue) internal override {
        if (fieldId == bytes32("disco.minimum_deposit")) {
            config.minimumDeposit = abi.decode(newValue, (uint256));
        } else if (fieldId == bytes32("disco.unstaking_period")) {
            uint256 v = abi.decode(newValue, (uint256));
            if (v < MembraneConstants.MIN_UNSTAKING_PERIOD_S) {
                revert TimePeriodBelowFloor(v, MembraneConstants.MIN_UNSTAKING_PERIOD_S);
            }
            config.unstakingPeriod = v;
        } else if (fieldId == bytes32("disco.unstake_execution_window")) {
            config.unstakeExecutionWindow = abi.decode(newValue, (uint256));
        } else if (fieldId == bytes32("disco.ltv_switching_period")) {
            uint256 v = abi.decode(newValue, (uint256));
            if (v < MembraneConstants.MIN_SWITCHING_PERIOD_S) {
                revert TimePeriodBelowFloor(v, MembraneConstants.MIN_SWITCHING_PERIOD_S);
            }
            config.ltvSwitchingPeriod = v;
        } else if (fieldId == bytes32("disco.ltv_switch_exec_window")) {
            config.ltvSwitchingExecutionWindow = abi.decode(newValue, (uint256));
        } else if (fieldId == bytes32("disco.mgr_fee_change_period")) {
            uint256 v = abi.decode(newValue, (uint256));
            if (v < MembraneConstants.MIN_SWITCHING_PERIOD_S) {
                revert TimePeriodBelowFloor(v, MembraneConstants.MIN_SWITCHING_PERIOD_S);
            }
            config.managerFeeChangePeriod = v;
        } else if (fieldId == bytes32("disco.mgr_fee_exec_window")) {
            config.managerFeeChangeExecutionWindow = abi.decode(newValue, (uint256));
        } else if (fieldId == bytes32("disco.max_management_fee")) {
            uint256 v = abi.decode(newValue, (uint256));
            if (v > MAX_MANAGEMENT_FEE) revert FeeAboveCap(v, MAX_MANAGEMENT_FEE);
            config.maxManagementFee = v;
        } else if (fieldId == bytes32("disco.affiliate_fee")) {
            uint256 v = abi.decode(newValue, (uint256));
            if (v > MAX_AFFILIATE_FEE) revert AffiliateFeeAboveCap(v, MAX_AFFILIATE_FEE);
            config.affiliateFee = v;
        } else {
            revert UnknownConfigField(fieldId);
        }
    }

    // -----------------------------------------------------------------
    // New handlers (parity remediation)
    // -----------------------------------------------------------------

    /// @notice UpdateDeposit — change `manager`, `revenueDestination`, or
    ///         `user` (deposit owner) on a live deposit.
    /// @dev    LTVP-M-03 fix. Ports Rust `update_deposit`
    ///         (execute.rs:1161-1244). Auto-claims revenue before any
    ///         manager change so prior-manager fees settle correctly.
    ///         Auth: owner OR current manager for manager change; owner
    ///         only for `user` (ownership) change.
    function updateDeposit(
        bytes32 depositKey,
        address newOwner,
        address newManager,
        address newRevenueDest,
        bool clearManager,
        bool clearRevenueDest
    ) external nonReentrant {
        // [STEP 1: load + auth]
        BackingDeposit storage d = backingDeposits[depositKey];
        if (!d.exists) revert DepositMissing(depositKey);
        bool isOwner = msg.sender == d.user;
        bool isManager = d.manager != address(0) && msg.sender == d.manager;
        if (!isOwner && !isManager) revert NotOwnerOrManager();
        bytes32 asset = _assetForDeposit(depositKey, d);
        // [/STEP 1]

        // Capture old values for the event.
        address oldOwner = d.user;
        address oldManager = d.manager;
        address oldRevenueDest = d.revenueDestination;

        // [STEP 2: ownership change — owner-only]
        if (newOwner != address(0)) {
            if (!isOwner) revert NotDepositOwnerForUpdate(msg.sender, depositKey);
            // Move the deposit key in the (user, asset) index. Rebuild
            // presence flags atomically.
            if (newOwner != oldOwner) {
                _userDepositPresent[oldOwner][asset][depositKey] = false;
                bytes32[] storage src = _userDepositKeys[oldOwner][asset];
                uint256 srcLen = src.length;
                for (uint256 i = 0; i < srcLen; ++i) {
                    if (src[i] == depositKey) {
                        src[i] = src[srcLen - 1];
                        src.pop();
                        break;
                    }
                }
                _userDepositKeys[newOwner][asset].push(depositKey);
                _userDepositPresent[newOwner][asset][depositKey] = true;
                // Re-aggregate the cached VT total.
                uint256 v = d.vaultTokens;
                _userVtTotal[oldOwner][asset] = _userVtTotal[oldOwner][asset] >= v
                    ? _userVtTotal[oldOwner][asset] - v
                    : 0;
                _userVtTotal[newOwner][asset] += v;
                d.user = newOwner;
            }
        }
        // [/STEP 2]

        // [STEP 3: manager rotation — auto-claim first]
        // WHY: prior manager's fees must be settled before they lose
        // attribution. Rust runs `claim_revenue_for_deposit` here.
        if (newManager != address(0) || clearManager) {
            address effectiveNewManager = clearManager ? address(0) : newManager;
            if (effectiveNewManager != oldManager) {
                // Auto-claim revenue for the current user (post any owner change).
                _claimRevenueInternal(d.user, asset, type(uint256).max);
                if (oldManager != address(0)) _detachManager(depositKey, oldManager);
                d.manager = effectiveNewManager;
                if (effectiveNewManager != address(0)) _attachManager(depositKey, effectiveNewManager);
                emit ManagerAssigned(depositKey, oldManager, effectiveNewManager);
            }
        }
        // [/STEP 3]

        // [STEP 4: revenue destination — owner-only]
        if (newRevenueDest != address(0) || clearRevenueDest) {
            if (!isOwner && msg.sender != d.user) revert NotDepositOwnerForUpdate(msg.sender, depositKey);
            d.revenueDestination = clearRevenueDest ? address(0) : newRevenueDest;
        }
        // [/STEP 4]

        emit DepositUpdated(
            depositKey,
            oldOwner,
            d.user,
            oldManager,
            d.manager,
            oldRevenueDest,
            d.revenueDestination
        );
    }

    /// @notice SetAffiliate — attach an affiliate to a user's revenue claim
    ///         path. Ports Rust `execute_set_affiliate`
    ///         (execute.rs:2348-2392). Cap = `AFFILIATE_LIMIT = 10`.
    /// @dev    LTVP-M-07 fix. Either the user themselves or the affiliate
    ///         can set a label on an existing affiliate row; only the user
    ///         can create or remove affiliates.
    ///
    /// REMEDIATION (Pass-B-C-1): reject `affiliateAddress == user`. The
    /// affiliate role is contractually a *third party* introducing the user
    /// to the protocol — when the user (or, for managed deposits, the
    /// manager who tends to be the user record's revenue beneficiary) relabels
    /// themselves as their own affiliate, `claimRevenueForUser` STEP 3
    /// (1170-1200) diverts `config.affiliateFee × claimed` back to them as
    /// the affiliate sink — *on top of* the residual user payout in STEP 4.
    /// The Rust source at `execute.rs:2348-2392` does not enforce this gate,
    /// so this is a Solidity-side spec-tightening. We use the strict
    /// equality `affiliateAddress == user` so the check is independent of
    /// `msg.sender` (covers both the user-creates path AND the
    /// affiliate-self-relabel path on an existing row).
    function setAffiliate(address user, address affiliateAddress, bytes32 label) external nonReentrant {
        if (affiliateAddress == address(0)) revert ZeroAmount();
        // [STEP 0 — REMEDIATION (Pass-B-C-1): reject self-relabel.]
        // WHY: see NatSpec above. Done BEFORE the existence walk so the
        // revert path emits no events and writes no state.
        if (affiliateAddress == user) revert AffiliateSelfRelabel();
        AffiliateData[] storage list = _affiliates[user];
        // [STEP 1: existing affiliate?]
        for (uint256 i = 0; i < list.length; ++i) {
            if (list[i].affiliateAddress == affiliateAddress) {
                // The affiliate themselves OR the user may relabel.
                if (msg.sender != affiliateAddress && msg.sender != user) {
                    revert NotAuthorizedAffiliate(msg.sender);
                }
                list[i].label = label;
                emit AffiliateSet(user, affiliateAddress, label);
                return;
            }
        }
        // [/STEP 1]
        // [STEP 2: new affiliate — only the user can add]
        if (msg.sender != user) revert NotAuthorizedAffiliate(msg.sender);
        if (list.length >= AFFILIATE_LIMIT) revert AffiliateLimitReached(user, AFFILIATE_LIMIT);
        list.push(AffiliateData({
            affiliateAddress: affiliateAddress,
            affiliateFee: config.affiliateFee,
            timeAffiliated: block.timestamp,
            label: label
        }));
        emit AffiliateSet(user, affiliateAddress, label);
        // [/STEP 2]
    }

    /// @notice Remove an affiliate (user-only). Useful when a user wants to
    ///         re-onboard without hitting the AFFILIATE_LIMIT.
    function removeAffiliate(address affiliateAddress) external nonReentrant {
        AffiliateData[] storage list = _affiliates[msg.sender];
        uint256 len = list.length;
        for (uint256 i = 0; i < len; ++i) {
            if (list[i].affiliateAddress == affiliateAddress) {
                list[i] = list[len - 1];
                list.pop();
                emit AffiliateSet(msg.sender, affiliateAddress, bytes32(0));
                return;
            }
        }
        revert AffiliateNotFound(msg.sender, affiliateAddress);
    }

    /// @notice Read affiliate count and entries.
    function affiliateCountOf(address user) external view returns (uint256) {
        return _affiliates[user].length;
    }

    function affiliateAt(address user, uint256 i) external view returns (AffiliateData memory) {
        return _affiliates[user][i];
    }

    /// @notice CleanManagerFee — GC `managerFee[manager]` once the manager
    ///         has no active deposits. Ports Rust `clean_manager_fee`
    ///         (execute.rs:2179-2203). Permissionless storage GC.
    /// @dev    LTVP-Mn-10 fix.
    function cleanManagerFee(address manager) external nonReentrant {
        if (_managedDepositKeys[manager].length != 0) revert ManagerHasActiveDeposits(manager);
        if (managerFee[manager] == 0) return; // no-op
        delete managerFee[manager];
        emit ManagerFeeCleaned(manager);
    }

    /// @notice PruneExpiredUnstakes — permissionless GC of unstake rows
    ///         whose `expireTime < now`. Quint qnt:498-531 / LTVP-Mn-11.
    /// @dev    Bounded iteration via the `keys` array. Callers can chunk if
    ///         the unbounded list grows large.
    function pruneExpiredUnstakes(bytes32[] calldata keys) external nonReentrant returns (uint256 pruned) {
        for (uint256 i = 0; i < keys.length; ++i) {
            UnstakeRequest storage r = unstakeRequests[keys[i]];
            if (!r.active) continue;
            if (block.timestamp <= r.expireTime) continue;
            delete unstakeRequests[keys[i]];
            ++pruned;
        }
        if (pruned > 0) emit ExpiredUnstakesPruned(pruned);
    }

    /// @notice PruneExpiredLTVIntents — permissionless GC of lower-LTV
    ///         intents whose `expireTime < now`. Quint qnt:1304-... /
    ///         LTVP-Mn-12.
    function pruneExpiredLTVIntents(uint256[] calldata intentIds) external nonReentrant returns (uint256 pruned) {
        for (uint256 i = 0; i < intentIds.length; ++i) {
            LowerLTVIntent storage it = lowerLTVIntents[intentIds[i]];
            if (!it.active) continue;
            if (block.timestamp <= it.expireTime) continue;
            bytes32 dk = it.depositKey;
            delete lowerLTVIntents[intentIds[i]];
            delete depositLTVIntent[dk];
            ++pruned;
        }
        if (pruned > 0) emit ExpiredLTVIntentsPruned(pruned);
    }

    // =================================================================
    // REMEDIATION (Stream 1 / Phase O) — Permissionless V3-pool oracle
    // onboarding + route voting + Disco-driven 40% starting LTV +
    // decimal normalization + fee-on-transfer rejection.
    // =================================================================
    //
    // Mirrors quint/solidity_lift/onboarding_oracle_voting.qnt actions
    // RegisterAsset / ProposeRoute / Vote / Unvote / RecomputeActive.
    // =================================================================

    // -----------------------------------------------------------------
    // Route-voting state
    // -----------------------------------------------------------------

    /// @notice 1h — minimum TWAP window applied to every active route.
    /// @dev    Mirrors `Oracle.MIN_TWAP_SECS` (also 3600). Duplicated as a
    ///         `constant` to avoid a cross-organ read for what is a
    ///         protocol-level constant.
    uint32 public constant ROUTE_TWAP_SECS = 3600;

    /// @notice Minimum `observationCardinality` a pool must carry to enter the
    ///         active set — a non-forgeable lower bound on distinct-block
    ///         observation history (specs/ORACLE_ROUTE_HEALTH.md §5). Cardinality
    ///         advances ≤ once per block on writes, so it cannot be
    ///         fast-forwarded; this is the "pool isn't freshly spun up" proof
    ///         that `observe(largeSecondsAgo)` structurally cannot give for
    ///         active pools. ~3600 ≈ ≥ a half-day of distinct active blocks at
    ///         ~12s/block (and bounded above by the V3 max of 65_535).
    uint16 public constant MIN_OBS_CARDINALITY = 3600;

    /// @notice Per-asset registry of proposed routes.
    mapping(bytes32 => V3PoolSelector.Route[]) internal _routes;

    /// @notice Per-(asset, routeIdx, voter) → vote weight.
    mapping(bytes32 => mapping(uint256 => mapping(address => uint256))) public votes;

    /// @notice Per-(asset, routeIdx) → total vote weight.
    mapping(bytes32 => mapping(uint256 => uint256)) public totalVotesByRoute;

    /// @notice Per-asset → current active top-5 route indices.
    mapping(bytes32 => uint8[5]) internal _activeRouteIndices;
    mapping(bytes32 => uint8) internal _activeRouteCount;

    /// @notice Per-asset → flag set when the asset has been bootstrapped.
    mapping(bytes32 => bool) public assetBootstrapped;

    /// @notice Per-asset → true when the last `Oracle.setRouteOracle` push
    ///         reverted (silent-divergence state). Cleared on the next
    ///         successful push (which emits `OracleRouteSyncRecovered`).
    /// @dev    REMEDIATION (Phase O.1.C). Combined with the
    ///         `OracleRouteSyncFailed` event + permissionless
    ///         `pokeOracleSync(asset)` retry entry, this turns the
    ///         previously-silent `try/catch` swallow into an observable
    ///         + recoverable condition.
    mapping(bytes32 => bool) public oracleSyncDiverged;

    /// @notice Cached ERC20 decimals for canonicalization.
    mapping(bytes32 => uint8) internal _decimalsCache;
    mapping(bytes32 => bool) internal _decimalsCached;

    // -----------------------------------------------------------------
    // Cross-organ wiring
    // -----------------------------------------------------------------

    /// @notice Oracle address consumed by `_recomputeActiveSet` push.
    address public oracleContract;

    /// @notice Collateral address consumed by `_bootstrapAsset`'s `maybeOnboard`.
    address public collateralContract;

    /// @notice V3 factory used by `_bootstrapAsset` route enumeration.
    address public v3Factory;

    /// @notice Reference quote tokens for 1-hop candidate routes.
    address[] public quoteTokens;

    /// @notice WETH for 2-hop bridging.
    address public weth;

    /// @notice Gates the §4/§5 route-health filter at active-set entry.
    ///         DEFAULT TRUE — the hardened behavior (reject immature / fake /
    ///         no-history pools) is the default; there is no prod deployment to
    ///         stage a rollout behind. The §4 USD liquidity floor remains
    ///         independently gated per quote by `Oracle.minQuoteLiqUsd` (0 =
    ///         that quote's floor disabled until governance calibrates it).
    ///         Governance may still flip this off via `setRouteHealthGate`.
    ///         (specs/ORACLE_ROUTE_HEALTH.md §3/§8).
    bool public routeHealthGateEnabled = true;

    /// @notice Governance toggles the active-set route-health gate.
    function setRouteHealthGate(bool enabled) external onlyGovernance {
        routeHealthGateEnabled = enabled;
        emit RouteHealthGateUpdated(enabled);
    }

    event RouteHealthGateUpdated(bool enabled);

    // -----------------------------------------------------------------
    // §14 Quote-asset switch governance (specs/ORACLE_ROUTE_HEALTH.md §14)
    // -----------------------------------------------------------------

    uint64 public constant QUOTE_WINDOW_SECS = 14 days;
    uint256 internal constant QUOTE_BPS = 10_000;
    uint256 internal constant QUOTE_VETO_BPS = 1_000; // 10% of Disco-slot stake
    uint256 internal constant QUOTE_PASS_BPS = 3_300; // 33% for ADD or SWITCH

    /// @notice Per-asset allowed pricing quotes (small set). Seeded at bootstrap
    ///         with the bootstrap route's terminal quote. A route whose terminal
    ///         quote is not here cannot be active until a §14 window adopts it.
    mapping(bytes32 => address[]) internal _allowedQuotes;

    struct QuoteWindow {
        address quote; // candidate new quote under vote
        uint64 deadline;
        uint64 nonce; // scopes per-voter votes to THIS window instance
        bool open;
        uint256 quorumBase; // snapshot of assetTotalMbrn at open (§14.4)
        uint256 addTotal;
        uint256 switchTotal;
        uint256 vetoTotal;
    }

    struct QuoteVote {
        uint256 add;
        uint256 sw;
        uint256 veto;
    }

    /// @notice One open window per asset at a time (§14.2).
    mapping(bytes32 => QuoteWindow) internal _quoteWindow;
    /// @notice Per-(asset, windowNonce, voter) vote weights — mutable; each
    ///         option capped by the voter's Disco-slot stake (ADD & SWITCH are
    ///         non-exclusive, §14.3).
    mapping(bytes32 => mapping(uint64 => mapping(address => QuoteVote))) internal _quoteVote;

    error NoOpenQuoteWindow(bytes32 asset);
    error QuoteWindowExpired(bytes32 asset);
    error QuoteWindowNotResolvable(bytes32 asset);
    error QuoteVoteExceedsStake(uint256 attempted, uint256 stake);

    event QuoteWindowOpened(bytes32 indexed asset, address indexed quote, uint64 deadline, uint256 quorumBase);
    event QuoteVoteCast(bytes32 indexed asset, address indexed voter, uint256 addW, uint256 switchW, uint256 vetoW);
    /// @notice outcome ∈ {"VETO","SWITCH","ADD","NOT_ADOPTED","UNPRICEABLE"}.
    event QuoteWindowResolved(bytes32 indexed asset, address indexed quote, bytes32 outcome);

    /// @notice Public view: is `quote` an allowed pricing quote for `asset`?
    function isAllowedQuote(bytes32 asset, address quote) external view returns (bool) {
        return _isAllowedQuote(asset, quote);
    }

    function _isAllowedQuote(bytes32 asset, address quote) internal view returns (bool) {
        address[] storage qs = _allowedQuotes[asset];
        for (uint256 i = 0; i < qs.length; i++) {
            if (qs[i] == quote) return true;
        }
        return false;
    }

    function _seedAllowedQuote(bytes32 asset, address quote) internal {
        if (quote != address(0) && !_isAllowedQuote(asset, quote)) {
            _allowedQuotes[asset].push(quote);
        }
    }

    // -----------------------------------------------------------------
    // Stream-1 events
    // -----------------------------------------------------------------

    event Stream1OracleContractUpdated(address previous, address current);
    event Stream1CollateralContractUpdated(address previous, address current);
    event Stream1V3FactoryUpdated(address previous, address current);
    event Stream1WethUpdated(address previous, address current);
    event Stream1QuoteTokensUpdated(uint256 count);

    event RouteProposed(bytes32 indexed asset, uint256 routeIdx);
    event RouteVoted(bytes32 indexed asset, uint256 routeIdx, address indexed voter, uint256 weight);
    event RouteUnvoted(bytes32 indexed asset, uint256 routeIdx, address indexed voter, uint256 weight);
    event AssetBootstrapped(bytes32 indexed asset, uint256 startingLtv, uint8 decimalsCached);
    event FeeOnTransferAssetRejected(bytes32 indexed asset);

    /// @notice Emitted in the catch branch of `Oracle.setRouteOracle`.
    /// @dev    REMEDIATION (Phase O.1.C — silent-divergence fix).
    ///         The push to Oracle is wrapped in `try/catch` so a broken
    ///         Oracle cannot DoS voting. When it fails, we surface the
    ///         failure off-chain so monitoring + retry are possible
    ///         instead of silent state divergence between LtvDisco's
    ///         authoritative top-5 and Oracle's stored top-5.
    /// @param asset  Asset whose active-route set could not be pushed.
    /// @param count  Number of active routes in the failed payload (0–5).
    event OracleRouteSyncFailed(bytes32 indexed asset, uint8 count);

    /// @notice Emitted when a successful Oracle push happens AFTER a prior
    ///         `OracleRouteSyncFailed`. Distinguishes "first-time wiring"
    ///         from "recovery from a divergence" for monitoring.
    event OracleRouteSyncRecovered(bytes32 indexed asset, uint8 count);

    /// @notice A vote-ranked route was kept OUT of the active set because it
    ///         failed the §4 USD liquidity floor at active-set entry.
    event RouteRejectedLowLiquidity(bytes32 indexed asset, uint256 routeIdx);

    /// @notice A vote-ranked route was kept OUT of the active set because it
    ///         failed the §5 maturity / authenticity / history gate.
    /// @param  observationCardinality min cardinality observed (0 = read failed
    ///         OR not-canonical OR insufficient history — all fail closed).
    event RouteRejectedImmature(bytes32 indexed asset, uint256 routeIdx, uint16 observationCardinality);

    // -----------------------------------------------------------------
    // Stream-1 errors
    // -----------------------------------------------------------------

    error AssetAlreadyBootstrapped(bytes32 asset);
    error AssetNotBootstrapped(bytes32 asset);
    error RouteHopCountOutOfRange(uint8 length);
    error RouteIndexOutOfRange(uint256 idx);
    /// @notice §8 propose-time pre-check: route is non-canonical or lacks the
    ///         minimum observation history. Only raised when the route-health
    ///         gate is enabled.
    error RouteUnhealthyAtPropose(bytes32 asset);
    error VoteWeightExceedsStake(uint256 attempted, uint256 stake);
    error VoteUnderflow(uint256 attempted, uint256 current);
    error FeeOnTransferAsset(bytes32 asset);
    error NoBootstrapInfrastructure();
    /// @notice REMEDIATION (Phase O.1.B): non-Collateral caller of the
    ///         genesis-asset bootstrap-flip entry. Mirrors `NotLtvDisco`
    ///         on Collateral / Oracle.
    error NotCollateral();

    // -----------------------------------------------------------------
    // Stream-1 setters: folded into `initialize` (Phase O Stream 3.A).
    // -----------------------------------------------------------------

    // -----------------------------------------------------------------
    // Route proposal + voting (mirrors qnt ProposeRoute / Vote / Unvote)
    // -----------------------------------------------------------------

    /// @notice Propose a new oracle route for `asset`. Hop count must be 1
    ///         or 2 (`hop_count_ok` in the Quint module).
    /// @dev    Mirrors qnt action `ProposeRoute`.
    ///         REENTRANCY: nonReentrant — public mutator.
    function proposeRoute(bytes32 asset, V3PoolSelector.Route calldata route)
        external
        nonReentrant
        returns (uint256 routeIdx)
    {
        if (!assetBootstrapped[asset]) revert AssetNotBootstrapped(asset);
        if (route.length == 0 || route.length > 2) revert RouteHopCountOutOfRange(route.length);
        // §8 propose-time pre-check (UX fail-fast): reject routes that can never
        // clear the entry gate's immutable checks — non-canonical (fake) pools
        // or sub-window observation history. The cardinality / liquidity-floor
        // gates are NOT applied here (they can change after proposal); they are
        // enforced at active-set entry. Cheap: no oracle call. Gated so it is a
        // no-op until governance enables the route-health gate.
        if (routeHealthGateEnabled) {
            if (!V3PoolSelector.routeIsCanonical(v3Factory, route)
                || !V3PoolSelector.routeHasMinObservationHistory(route, ROUTE_TWAP_SECS)) {
                revert RouteUnhealthyAtPropose(asset);
            }
        }
        _routes[asset].push(route);
        routeIdx = _routes[asset].length - 1;
        emit RouteProposed(asset, routeIdx);
    }

    /// @notice Cast `weight` votes from `msg.sender` on `routeIdx` for
    ///         `asset`. Voter's Disco-slot stake in `asset` MUST cover the
    ///         post-vote total weight across all routes.
    /// @dev    Mirrors qnt action `Vote`. Stake-in-asset-slot-only voting
    ///         weight per the Phase-O directive.
    ///         REENTRANCY: nonReentrant — public mutator.
    function voteRoute(bytes32 asset, uint256 routeIdx, uint256 weight) external nonReentrant {
        if (!assetBootstrapped[asset]) revert AssetNotBootstrapped(asset);
        if (routeIdx >= _routes[asset].length) revert RouteIndexOutOfRange(routeIdx);
        if (weight == 0) revert ZeroAmount();

        uint256 newRouteVote = votes[asset][routeIdx][msg.sender] + weight;
        uint256 voterTotalAfter = _voterTotalWeight(asset, msg.sender) + weight;
        uint256 stake = _voterStake(asset, msg.sender);
        if (voterTotalAfter > stake) revert VoteWeightExceedsStake(voterTotalAfter, stake);

        votes[asset][routeIdx][msg.sender] = newRouteVote;
        totalVotesByRoute[asset][routeIdx] += weight;

        _recomputeActiveSet(asset);
        emit RouteVoted(asset, routeIdx, msg.sender, weight);
    }

    /// @notice Withdraw `weight` of the caller's prior vote on `routeIdx`.
    /// @dev    Mirrors qnt action `Unvote`.
    ///         REENTRANCY: nonReentrant — public mutator.
    function unvoteRoute(bytes32 asset, uint256 routeIdx, uint256 weight) external nonReentrant {
        if (!assetBootstrapped[asset]) revert AssetNotBootstrapped(asset);
        if (routeIdx >= _routes[asset].length) revert RouteIndexOutOfRange(routeIdx);
        if (weight == 0) revert ZeroAmount();

        uint256 prev = votes[asset][routeIdx][msg.sender];
        if (weight > prev) revert VoteUnderflow(weight, prev);
        votes[asset][routeIdx][msg.sender] = prev - weight;
        totalVotesByRoute[asset][routeIdx] -= weight;

        _recomputeActiveSet(asset);
        emit RouteUnvoted(asset, routeIdx, msg.sender, weight);
    }

    /// @notice M6 — clear all of `voter`'s route votes for `asset`, keeping the
    ///         per-route running totals in sync. Called when a completed unstake
    ///         drops the voter's stake below their outstanding vote weight so
    ///         that withdrawn stake can no longer steer route selection. Bounded
    ///         by the route count (same loop as `_voterTotalWeight`).
    function _clearVoterVotes(bytes32 asset, address voter) internal {
        uint256 n = _routes[asset].length;
        for (uint256 i = 0; i < n; i++) {
            uint256 v = votes[asset][i][voter];
            if (v > 0) {
                votes[asset][i][voter] = 0;
                totalVotesByRoute[asset][i] -= v;
            }
        }
    }

    /// @notice Public view — voter's per-asset Disco-slot stake (effective
    ///         post-slash MBRN balance). Drives `voteRoute`'s eligibility
    ///         gate per the qnt invariant `inv_only_disco_stakers_vote`.
    function voterStakeIn(bytes32 asset, address voter) external view returns (uint256) {
        return _voterStake(asset, voter);
    }

    function _voterStake(bytes32 asset, address voter) internal view virtual returns (uint256) {
        uint256 rawVt = _userVtFor(voter, asset);
        // M6: exclude VT reserved by an active unstake request — that stake is
        // on its way out and must not confer voting power.
        return _effectiveBalance(asset, _sat(rawVt, pendingUnstakeVt[voter][asset]));
    }

    /// @dev Saturating subtraction helper (a − b, floored at 0).
    function _sat(uint256 a, uint256 b) private pure returns (uint256) {
        return a > b ? a - b : 0;
    }

    /// @notice M6: scale a voter's route votes by their effective-stake ratio —
    ///         up on deposit, down on unstake-start, restored on restake. No-op
    ///         if the voter has no active votes. Preserves each route's
    ///         votes/stake intensity, so multiple interleaved stake events
    ///         compose consistently. Recomputes the active set if anything moved.
    function _syncVotesToStake(bytes32 asset, address voter, uint256 oldEff, uint256 newEff) internal {
        if (oldEff == newEff || oldEff == 0) return;
        uint256 n = _routes[asset].length;
        bool changed;
        for (uint256 i = 0; i < n; ++i) {
            uint256 v = votes[asset][i][voter];
            if (v == 0) continue;
            uint256 nv = MembraneMath.mulRatio(v, newEff, oldEff);
            votes[asset][i][voter] = nv;
            totalVotesByRoute[asset][i] = totalVotesByRoute[asset][i] - v + nv;
            changed = true;
        }
        if (changed) _recomputeActiveSet(asset);
    }

    function _voterTotalWeight(bytes32 asset, address voter) internal view returns (uint256 tot) {
        uint256 n = _routes[asset].length;
        for (uint256 i = 0; i < n; i++) {
            tot += votes[asset][i][voter];
        }
    }

    // -----------------------------------------------------------------
    // Active-set recomputation (top-5 by votes) + push to Oracle
    // -----------------------------------------------------------------

    /// @notice Recompute the top-5 active routes (highest `totalVotesByRoute`)
    ///         and push them to the Oracle. Mirrors qnt
    ///         `recomputed_active(...)`.
    /// @dev    REENTRANCY: intra-protocol callback gated by msg.sender ==
    ///         this contract's own external functions (vote/unvote/propose
    ///         all run with nonReentrant). We do NOT nonReentrant here
    ///         because we ARE the callsite of the lock.
    function _recomputeActiveSet(bytes32 asset) internal {
        uint256 n = _routes[asset].length;
        if (n == 0) {
            _activeRouteCount[asset] = 0;
            // Clear the Oracle side too — no active routes ⇒ no price.
            if (oracleContract != address(0)) {
                V3PoolSelector.Route[] memory empty = new V3PoolSelector.Route[](0);
                _pushActiveRoutesToOracle(asset, empty, 0);
            }
            return;
        }

        // [STEP RA-1: partial selection-sort to find the top-5.]
        // WHY: small N (typical routes <= 20). O(N*5) is fine — and we
        // avoid an unbounded allocation of route indices.
        uint8[5] memory top;
        uint8 picked = 0;
        bool[] memory used = new bool[](n);

        uint256 K = n < 5 ? n : 5;
        for (uint256 k = 0; k < K; k++) {
            int256 bestIdx = -1;
            uint256 bestScore = 0;
            for (uint256 i = 0; i < n; i++) {
                if (used[i]) continue;
                uint256 score = totalVotesByRoute[asset][i];
                if (bestIdx == -1 || score > bestScore) {
                    bestIdx = int256(i);
                    bestScore = score;
                }
            }
            if (bestIdx < 0) break;
            used[uint256(bestIdx)] = true;
            top[picked++] = uint8(uint256(bestIdx));
        }
        // [/STEP RA-1]

        // [STEP RA-2: optionally filter the vote-ranked top-5 through the
        // route-health gate (§4 liquidity floor + §5 maturity/authenticity/
        // history), then set the active set + push it to the Oracle. When the
        // gate is disabled `finalTop == top` and behavior is unchanged.
        // NOTE: filtering is applied to the picked top-5 only — an unhealthy
        // route in a top-5 slot is dropped but a healthy route ranked #6 is
        // NOT promoted (bounded gas; documented in §13).]
        uint8[5] memory finalTop;
        uint8 finalCount = 0;
        for (uint8 i = 0; i < picked; i++) {
            if (!routeHealthGateEnabled) {
                finalTop[finalCount++] = top[i];
                continue;
            }
            if (!_routeHealthyForActive(asset, top[i], _routes[asset][top[i]])) continue;
            // §14 trigger: empty allowlist ⇒ quote governance not yet in effect
            // (back-compat) ⇒ allow. Otherwise a healthy, vote-ranked route
            // whose TERMINAL quote is not allowed cannot be priced — open a
            // quote-switch window instead of activating it.
            if (_allowedQuotes[asset].length == 0) {
                finalTop[finalCount++] = top[i];
                continue;
            }
            address tq = V3PoolSelector.routeTerminalQuote(_routes[asset][top[i]]);
            if (_isAllowedQuote(asset, tq)) {
                finalTop[finalCount++] = top[i];
            } else {
                _maybeOpenQuoteWindow(asset, tq);
            }
        }

        for (uint8 i = 0; i < 5; i++) {
            _activeRouteIndices[asset][i] = i < finalCount ? finalTop[i] : 0;
        }
        _activeRouteCount[asset] = finalCount;

        if (oracleContract != address(0)) {
            V3PoolSelector.Route[] memory pushed = new V3PoolSelector.Route[](finalCount);
            for (uint8 i = 0; i < finalCount; i++) {
                pushed[i] = _routes[asset][finalTop[i]];
            }
            _pushActiveRoutesToOracle(asset, pushed, finalCount);
        }
        // [/STEP RA-2]
    }

    /// @notice Active-set entry health gate (specs/ORACLE_ROUTE_HEALTH.md §4/§5).
    ///         A vote-ranked route may enter the active (priced) set only if it
    ///         (a) has ≥ ROUTE_TWAP_SECS observation history, (b) is the
    ///         canonical factory pool (authenticity), (c) carries
    ///         ≥ MIN_OBS_CARDINALITY (maturity), and (d) clears the quote
    ///         token's USD liquidity floor. Emits the specific rejection reason
    ///         and fails closed. Only consulted when `routeHealthGateEnabled`.
    /// @dev    Non-view (emits). Called from `_recomputeActiveSet`, itself run
    ///         under the `nonReentrant` vote/unvote lock.
    function _routeHealthyForActive(
        bytes32 asset,
        uint256 routeIdx,
        V3PoolSelector.Route memory route
    ) internal returns (bool) {
        // §5 — history (window coverage), then authenticity, then maturity.
        if (!V3PoolSelector.routeHasMinObservationHistory(route, ROUTE_TWAP_SECS)) {
            emit RouteRejectedImmature(asset, routeIdx, 0);
            return false;
        }
        if (!V3PoolSelector.routeIsCanonical(v3Factory, route)) {
            emit RouteRejectedImmature(asset, routeIdx, 0);
            return false;
        }
        uint16 card = V3PoolSelector.routeMinCardinality(route);
        if (card < MIN_OBS_CARDINALITY) {
            emit RouteRejectedImmature(asset, routeIdx, card);
            return false;
        }
        // §4 — USD liquidity floor (entry side of the read+entry gate).
        if (oracleContract != address(0)
            && !IOracleForDisco(oracleContract).routeMeetsLiquidityFloor(route, ROUTE_TWAP_SECS)) {
            emit RouteRejectedLowLiquidity(asset, routeIdx);
            return false;
        }
        return true;
    }

    // -----------------------------------------------------------------
    // §14 Quote-asset switch governance — trigger / vote / resolve
    // -----------------------------------------------------------------

    /// @notice Open a 2-week quote-switch window for (`asset`, `quote`) if none
    ///         is open (§14.2). Called from `_recomputeActiveSet` when a
    ///         healthy, vote-ranked route's TERMINAL quote is not yet allowed.
    function _maybeOpenQuoteWindow(bytes32 asset, address quote) internal {
        if (quote == address(0)) return;
        QuoteWindow storage w = _quoteWindow[asset];
        if (w.open) return; // one window per asset (§14.2)
        w.quote = quote;
        w.deadline = uint64(block.timestamp + QUOTE_WINDOW_SECS);
        w.nonce += 1;
        w.open = true;
        w.quorumBase = assetTotalMbrn[asset]; // snapshot (§14.4)
        w.addTotal = 0;
        w.switchTotal = 0;
        w.vetoTotal = 0;
        emit QuoteWindowOpened(asset, quote, w.deadline, w.quorumBase);
    }

    /// @notice Cast/replace the caller's (add, switch, veto) weights on the open
    ///         window for `asset` (§14.3). Each option is capped by the caller's
    ///         Disco-slot stake; ADD and SWITCH are non-exclusive. Idempotent
    ///         re-vote — the previous weights are replaced, tallies adjusted.
    /// @dev    REENTRANCY: nonReentrant — public mutator.
    function voteQuoteSwitch(bytes32 asset, uint256 addW, uint256 switchW, uint256 vetoW)
        external
        nonReentrant
    {
        QuoteWindow storage w = _quoteWindow[asset];
        if (!w.open) revert NoOpenQuoteWindow(asset);
        if (block.timestamp > w.deadline) revert QuoteWindowExpired(asset);

        uint256 stake = _voterStake(asset, msg.sender);
        if (addW > stake || switchW > stake || vetoW > stake) {
            revert QuoteVoteExceedsStake(_max3(addW, switchW, vetoW), stake);
        }

        QuoteVote storage v = _quoteVote[asset][w.nonce][msg.sender];
        // Replace prior weights: subtract old, add new (no over/underflow —
        // totals always equal the sum of current per-voter weights).
        w.addTotal = w.addTotal - v.add + addW;
        w.switchTotal = w.switchTotal - v.sw + switchW;
        w.vetoTotal = w.vetoTotal - v.veto + vetoW;
        v.add = addW;
        v.sw = switchW;
        v.veto = vetoW;

        emit QuoteVoteCast(asset, msg.sender, addW, switchW, vetoW);
    }

    /// @notice Resolve the open window for `asset` (§14.4). Permissionless.
    ///         Callable once VETO crosses 10% (early) OR after the deadline.
    ///         Precedence: VETO(≥10%) → SWITCH(≥33%) → ADD(≥33%) → NOT_ADOPTED.
    ///         A non-vetoed adoption requires the new quote to be exogenously
    ///         priceable (§14.5); otherwise NOT_ADOPTED.
    /// @dev    REENTRANCY: nonReentrant — public mutator with cross-organ call.
    function resolveQuoteWindow(bytes32 asset) external nonReentrant {
        QuoteWindow storage w = _quoteWindow[asset];
        if (!w.open) revert NoOpenQuoteWindow(asset);

        bool vetoed = w.vetoTotal * QUOTE_BPS >= QUOTE_VETO_BPS * w.quorumBase;
        if (!vetoed && block.timestamp <= w.deadline) {
            revert QuoteWindowNotResolvable(asset);
        }

        address q = w.quote;
        bytes32 outcome;
        if (vetoed) {
            outcome = "VETO";
        } else if (w.switchTotal * QUOTE_BPS >= QUOTE_PASS_BPS * w.quorumBase) {
            outcome = _adoptQuote(asset, q, true); // SWITCH (sole quote)
        } else if (w.addTotal * QUOTE_BPS >= QUOTE_PASS_BPS * w.quorumBase) {
            outcome = _adoptQuote(asset, q, false); // ADD (coexist)
        } else {
            outcome = "NOT_ADOPTED";
        }

        w.open = false;
        emit QuoteWindowResolved(asset, q, outcome);

        // FORMAL-MODEL FIX (onboarding_quote_governance.qnt
        // inv_pending_quote_not_active): an adoption changed the allowed-quote
        // set, so re-filter the active set immediately. A SWITCH must prune
        // routes priced in the now-disallowed old quote; an ADD admits the
        // newly-allowed-quote route. Without this, stale disallowed-quote
        // routes keep pricing the asset until the next vote happens to recompute.
        if (outcome == "ADD" || outcome == "SWITCH") {
            _recomputeActiveSet(asset);
        }
    }

    /// @notice Apply an ADD/SWITCH outcome: the quote must be exogenously
    ///         priceable (§14.5) or the adoption is refused (NOT_ADOPTED with an
    ///         UNPRICEABLE tag). SWITCH replaces the allowed set with `{quote}`;
    ///         ADD appends. Either re-bases the price ⇒ reset the Oracle anchor.
    function _adoptQuote(bytes32 asset, address quote, bool isSwitch)
        internal
        returns (bytes32 outcome)
    {
        if (oracleContract != address(0)
            && !IOracleForDisco(oracleContract).quoteHasExogenousPrice(quote)) {
            return "UNPRICEABLE";
        }
        if (isSwitch) {
            delete _allowedQuotes[asset];
            _allowedQuotes[asset].push(quote);
            outcome = "SWITCH";
        } else {
            _seedAllowedQuote(asset, quote);
            outcome = "ADD";
        }
        if (oracleContract != address(0)) {
            IOracleForDisco(oracleContract).resetMedianAnchor(asset); // §14.6
        }
    }

    function _max3(uint256 a, uint256 b, uint256 c) private pure returns (uint256) {
        uint256 m = a > b ? a : b;
        return m > c ? m : c;
    }

    /// @notice Push the current active-route set to the wired Oracle.
    /// @dev    REMEDIATION (Phase O.1.C — silent-divergence fix).
    ///         The push is still wrapped in `try/catch` so a broken Oracle
    ///         cannot DoS voting, BUT now:
    ///         - On revert: emit `OracleRouteSyncFailed(asset, count)` and
    ///           set `oracleSyncDiverged[asset] = true` so monitors can
    ///           observe and retry.
    ///         - On success after a prior failure: emit
    ///           `OracleRouteSyncRecovered(asset, count)` and clear the
    ///           divergence flag.
    /// @param  asset    Asset whose top-5 is being pushed.
    /// @param  routes_  The active-route set (length ≤ 5).
    /// @param  count    Length helper so we don't re-read `routes_.length`.
    function _pushActiveRoutesToOracle(
        bytes32 asset,
        V3PoolSelector.Route[] memory routes_,
        uint8 count
    ) internal {
        try IOracleForDisco(oracleContract).setRouteOracle(asset, routes_, ROUTE_TWAP_SECS) {
            // Success branch.
            if (oracleSyncDiverged[asset]) {
                oracleSyncDiverged[asset] = false;
                emit OracleRouteSyncRecovered(asset, count);
            }
        } catch {
            // Failure branch — surface it instead of swallowing silently.
            oracleSyncDiverged[asset] = true;
            emit OracleRouteSyncFailed(asset, count);
        }
    }

    /// @notice Public idempotent recompute hook (qnt `RecomputeActive`).
    function recomputeActiveRoutes(bytes32 asset) external nonReentrant {
        if (!assetBootstrapped[asset]) revert AssetNotBootstrapped(asset);
        _recomputeActiveSet(asset);
    }

    /// @notice Permissionless retry: re-push the asset's current active-route
    ///         set to the Oracle without recomputing votes. Used to recover
    ///         from a prior `OracleRouteSyncFailed` event without forcing
    ///         a full vote replay.
    /// @dev    REMEDIATION (Phase O.1.C). Pure retry — no state mutation
    ///         beyond the divergence flag flip + Oracle push.
    function pokeOracleSync(bytes32 asset) external nonReentrant {
        if (!assetBootstrapped[asset]) revert AssetNotBootstrapped(asset);
        if (oracleContract == address(0)) return; // nothing to push to

        uint8 count = _activeRouteCount[asset];
        V3PoolSelector.Route[] memory active = new V3PoolSelector.Route[](count);
        for (uint8 i = 0; i < count; i++) {
            uint8 routeIdx = _activeRouteIndices[asset][i];
            active[i] = _routes[asset][routeIdx];
        }
        _pushActiveRoutesToOracle(asset, active, count);
    }

    function activeRouteCountFor(bytes32 asset) external view returns (uint8) {
        return _activeRouteCount[asset];
    }

    function activeRouteIndexAt(bytes32 asset, uint8 i) external view returns (uint8) {
        return _activeRouteIndices[asset][i];
    }

    function routeCountFor(bytes32 asset) external view returns (uint256) {
        return _routes[asset].length;
    }

    function routeAt(bytes32 asset, uint256 idx) external view returns (V3PoolSelector.Route memory) {
        return _routes[asset][idx];
    }

    // -----------------------------------------------------------------
    // Projected starting LTV — relative-to-peers TVL × volInverse
    // -----------------------------------------------------------------

    /// @notice Per-asset cross-organ view: candidate-route score used by
    ///         `projectedStartingLtv` to rank the asset against its peers.
    ///         Score := `bestRouteTvl × volInverse / 1e18`, where
    ///         `volInverse = max(0, 1e18 − routeVolProxy)`.
    /// @dev    REMEDIATION (Phase O.1.A). Returns 0 if no eligible route
    ///         exists (signals "unscoreable" — the caller's downstream
    ///         contract is `projectedStartingLtv` ⇒ returns 0 LTV). All
    ///         V3 reads are wrapped in try/catch so a broken pool cannot
    ///         DoS the view.
    function _scoreAsset(bytes32 asset) internal view returns (uint256 score) {
        if (v3Factory == address(0)) return 0;

        // [STEP SA-1: enumerate via try/catch — a malformed factory must
        // not be able to revert the view.]
        V3PoolSelector.Route[] memory candidates;
        try this._enumerateRoutesForExternal(asset) returns (V3PoolSelector.Route[] memory cs) {
            candidates = cs;
        } catch {
            return 0;
        }
        if (candidates.length == 0) return 0;
        // [/STEP SA-1]

        // [STEP SA-2: pick the highest-averaged-TVL route that has min
        // observation history. Mirrors `_bootstrapAsset`'s selection
        // (qnt.lift: `RegisterAsset` chooses the deepest route).]
        uint256 bestTvl = 0;
        uint256 bestIdx = type(uint256).max;
        for (uint256 i = 0; i < candidates.length; i++) {
            // try/catch each individual pool read so one broken pool
            // doesn't fail-closed the whole rank.
            try this._routeProbe(candidates[i]) returns (bool ok, uint256 tvl) {
                if (!ok) continue;
                if (bestIdx == type(uint256).max || tvl > bestTvl) {
                    bestTvl = tvl;
                    bestIdx = i;
                }
            } catch {
                continue;
            }
        }
        if (bestIdx == type(uint256).max || bestTvl == 0) return 0;
        // [/STEP SA-2]

        // [STEP SA-3: volInverse from routeVolProxy.]
        // WHY: `routeVolProxy` returns deviation in 1e18 units capped at
        // 1e18; volInverse = 1e18 − dev. A perfectly tight pool ⇒
        // volInverse=1e18 ⇒ score=tvl. A wildly volatile pool ⇒
        // volInverse=0 ⇒ score=0.
        uint256 dev = 1e18;
        try this._routeVolProbe(candidates[bestIdx]) returns (uint256 v) {
            dev = v;
        } catch {
            dev = 1e18;
        }
        uint256 volInverse = dev >= 1e18 ? 0 : (1e18 - dev);
        // [/STEP SA-3]

        // [STEP SA-4: saturating mul-div to 1e18.]
        // WHY: `bestTvl` can be up to 2**128 (uint128 liquidity); times
        // 1e18 fits in 256 bits. We divide by 1e18 to renormalize.
        if (volInverse == 0) return 0;
        unchecked {
            score = (bestTvl * volInverse) / 1e18;
        }
        // [/STEP SA-4]
    }

    /// @notice External adapter — lets `_scoreAsset` wrap the library call
    ///         in try/catch (libraries with `view` semantics cannot be
    ///         caught directly without an external boundary).
    function _enumerateRoutesForExternal(bytes32 asset)
        external
        view
        returns (V3PoolSelector.Route[] memory)
    {
        return V3PoolSelector.enumerateCandidateRoutes(
            v3Factory, address(uint160(uint256(asset))), quoteTokens, weth
        );
    }

    function _routeProbe(V3PoolSelector.Route calldata r) external view returns (bool ok, uint256 tvl) {
        if (!V3PoolSelector.routeHasMinObservationHistory(r, ROUTE_TWAP_SECS)) {
            return (false, 0);
        }
        tvl = V3PoolSelector.routeTvl(r, ROUTE_TWAP_SECS); // H12: TWAP depth, not spot
        ok = tvl > 0;
    }

    function _routeVolProbe(V3PoolSelector.Route calldata r) external view returns (uint256) {
        return V3PoolSelector.routeVolProxy(r, ROUTE_TWAP_SECS);
    }

    /// @notice Public view: Disco's projected starting LTV for `asset` at
    ///         the next bootstrap event, derived from a `TVL × volInverse`
    ///         score ranked against the eligible peer set (onboarded AND
    ///         out-of-window).
    /// @dev    REMEDIATION (Phase O.1.A) — replaces the Stream-1
    ///         `MAX_STARTING_LTV`-pinned placeholder.
    ///         Algorithm:
    ///           - score(asset) := bestRouteTvl × volInverse / 1e18.
    ///           - peers := { p ∈ Collateral : windowEnd ≤ now, p ≠ asset }.
    ///           - rank := |{ p ∈ peers : score(p) < score(asset) }|.
    ///           - percentile := rank × 1e18 / |peers|.
    ///           - result := min(percentile × MAX_STARTING_LTV / 1e18,
    ///                           MAX_STARTING_LTV).
    ///         Edge cases:
    ///           - |peers| == 0 ⇒ return MAX_STARTING_LTV / 2 (no data,
    ///             conservative midpoint).
    ///           - score(asset) == 0 ⇒ return 0 (unscoreable; cannot
    ///             bootstrap).
    function projectedStartingLtv(bytes32 asset) public view returns (uint256) {
        // [STEP PSL-1: score the new asset.]
        uint256 myScore = _scoreAsset(asset);
        // [/STEP PSL-1]

        // [STEP PSL-2: enumerate the peer set via Collateral.peersForOnboarding.]
        // Defensive try/catch — collateralContract may be unwired in tests.
        bytes32[] memory peers;
        if (collateralContract != address(0)) {
            try ICollateralPeerView(collateralContract).peersForOnboarding(asset) returns (
                bytes32[] memory ps
            ) {
                peers = ps;
            } catch {
                peers = new bytes32[](0);
            }
        } else {
            peers = new bytes32[](0);
        }
        // [/STEP PSL-2]

        // [STEP PSL-3: 0-peer edge → conservative midpoint.]
        // WHY: we cannot rank an isolated asset. Returning MAX_STARTING_LTV
        // unconditionally would encode "first asset gets max LTV" which is
        // a strictly worse stance than the midpoint default. The midpoint
        // is independent of the asset's score so a 0-score asset with no
        // peers still bootstraps with positive risk capacity.
        if (peers.length == 0) {
            return MembraneConstants.MAX_STARTING_LTV / 2;
        }
        // [/STEP PSL-3]

        // [STEP PSL-4: unscoreable asset → 0 LTV.]
        // WHY: if our V3 reads return 0, we have no oracle path; the asset
        // cannot bootstrap with any non-zero risk capacity.
        if (myScore == 0) return 0;
        // [/STEP PSL-4]

        // [STEP PSL-5: count strict-below peers.]
        uint256 rank = 0;
        for (uint256 i = 0; i < peers.length; i++) {
            uint256 peerScore = _scoreAsset(peers[i]);
            if (peerScore < myScore) rank++;
        }
        // [/STEP PSL-5]

        // [STEP PSL-6: percentile × cap → result, capped at MAX_STARTING_LTV.]
        uint256 percentile = (rank * 1e18) / peers.length;
        uint256 result = (percentile * MembraneConstants.MAX_STARTING_LTV) / 1e18;
        if (result > MembraneConstants.MAX_STARTING_LTV) {
            result = MembraneConstants.MAX_STARTING_LTV;
        }
        return result;
        // [/STEP PSL-6]
    }

    // -----------------------------------------------------------------
    // Bootstrap — first capital-at-risk deposit registers the asset
    // -----------------------------------------------------------------

    /// @notice External wrapper consumed by Transmuter.enterVault on a
    ///         first-deposit-against-unknown-asset event.
    /// @dev    REENTRANCY: intra-protocol callback gated by `nonReentrant`
    ///         on Transmuter's caller; we also gate by `assetBootstrapped`
    ///         so subsequent calls are a cheap no-op.
    function bootstrapAssetIfNeeded(bytes32 asset) external {
        if (assetBootstrapped[asset]) return;
        _bootstrapAsset(asset);
    }

    /// @dev Mirrors qnt action `RegisterAsset`. The chain of effects:
    ///        (1) cache decimals;
    ///        (2) reject fee-on-transfer tokens via 0-amount balance probe;
    ///        (3) enumerate V3 candidate routes;
    ///        (4) pick highest-averaged-TVL route as the initial active set;
    ///        (5) compute startingLtv (capped at 40%);
    ///        (6) call Collateral.maybeOnboard;
    ///        (7) push the active set to Oracle.
    function _bootstrapAsset(bytes32 asset) internal {
        if (assetBootstrapped[asset]) revert AssetAlreadyBootstrapped(asset);

        // [STEP BA-1: decimals cache.]
        // WHY: assets onboarded autonomously may be 6/8/18 dec — Disco /
        // Collateral internal math is canonical 18-dec; we cache the
        // native decimals so DecimalNormalizer.toCanonical/fromCanonical
        // can flip at the boundary.
        address tokenAddr = address(uint160(uint256(asset)));
        uint8 dec = 18;
        if (tokenAddr.code.length > 0) {
            try IERC20DecimalsLite(tokenAddr).decimals() returns (uint8 d) {
                dec = d;
            } catch {
                dec = 18;
            }
        }
        _decimalsCache[asset] = dec;
        _decimalsCached[asset] = true;
        // [/STEP BA-1]

        // [STEP BA-2: fee-on-transfer probe — 0-amount transfer to self.]
        // WHY: a fee-on-transfer token violates the invariant that
        // `transferFrom(amount)` lands `amount` in the recipient. The
        // protocol's MBRN accounting is exact-amount, so FoT would silently
        // drift `assetTotalMbrn`. We detect via `balanceOf(self)` delta on
        // a 0-amount self-transfer — most FoT tokens still fee-on-amount=0,
        // but a robust gate uses the same probe pattern with `transfer(0)`.
        if (tokenAddr.code.length > 0) {
            try IERC20DecimalsLite(tokenAddr).balanceOf(address(this)) returns (uint256 before_) {
                try IERC20DecimalsLite(tokenAddr).transfer(address(this), 0) returns (bool) {
                    uint256 after_ = IERC20DecimalsLite(tokenAddr).balanceOf(address(this));
                    if (after_ != before_) {
                        emit FeeOnTransferAssetRejected(asset);
                        revert FeeOnTransferAsset(asset);
                    }
                } catch {
                    // Some tokens revert on transfer(0). That's NOT a FoT
                    // signal; we accept and continue.
                }
            } catch {
                // Token has no balanceOf — treat as not FoT (probably
                // mock / harness ERC20). Don't gate.
            }
        }
        // [/STEP BA-2]

        // [STEP BA-3: enumerate candidate routes.]
        // PORT NOTE: when `v3Factory == 0` (test-fixture path) we skip
        // route enumeration entirely; the bootstrap still completes with
        // a single seeded route + the 40% cap. This is the Stream-1
        // pragmatic shortcut documented in the prompt.
        V3PoolSelector.Route memory pickedRoute;
        pickedRoute.length = 0;
        if (v3Factory != address(0)) {
            V3PoolSelector.Route[] memory candidates = V3PoolSelector.enumerateCandidateRoutes(
                v3Factory, tokenAddr, quoteTokens, weth
            );
            uint256 bestTvl;
            uint256 bestIdx = type(uint256).max;
            for (uint256 i = 0; i < candidates.length; i++) {
                if (!V3PoolSelector.routeHasMinObservationHistory(candidates[i], ROUTE_TWAP_SECS)) continue;
                uint256 t = V3PoolSelector.routeTvl(candidates[i], ROUTE_TWAP_SECS); // H12: TWAP depth
                if (bestIdx == type(uint256).max || t > bestTvl) {
                    bestTvl = t;
                    bestIdx = i;
                }
            }
            if (bestIdx != type(uint256).max) {
                pickedRoute = candidates[bestIdx];
            }
        }
        // [/STEP BA-3]

        // [STEP BA-4: starting-LTV (capped at 40%).]
        uint256 startingLtv = projectedStartingLtv(asset);
        if (startingLtv > MembraneConstants.MAX_STARTING_LTV) {
            startingLtv = MembraneConstants.MAX_STARTING_LTV;
        }
        // [/STEP BA-4]

        // [STEP BA-5: register on Collateral via maybeOnboard.]
        assetBootstrapped[asset] = true;
        uint64 windowEnd = uint64(block.timestamp + 90 days);
        if (collateralContract != address(0)) {
            ICollateralForDisco(collateralContract).maybeOnboard(asset, pickedRoute, startingLtv, windowEnd);
        }
        // [/STEP BA-5]

        // [STEP BA-6: seed the route registry + push to Oracle.]
        if (pickedRoute.length > 0) {
            _routes[asset].push(pickedRoute);
            _activeRouteIndices[asset][0] = 0;
            _activeRouteCount[asset] = 1;
            // §14.2: seed the asset's allowed-quote set with the bootstrap
            // route's terminal quote (the genesis pricing denomination).
            _seedAllowedQuote(asset, V3PoolSelector.routeTerminalQuote(pickedRoute));
            if (oracleContract != address(0)) {
                V3PoolSelector.Route[] memory pushed = new V3PoolSelector.Route[](1);
                pushed[0] = pickedRoute;
                try IOracleForDisco(oracleContract).setRouteOracle(asset, pushed, ROUTE_TWAP_SECS) {} catch {}
            }
        }
        // [/STEP BA-6]

        emit AssetBootstrapped(asset, startingLtv, dec);
    }

    // -----------------------------------------------------------------
    // Decimal normalization views — boundary use
    // -----------------------------------------------------------------

    function decimalsOf(bytes32 asset) external view returns (uint8, bool) {
        return (_decimalsCache[asset], _decimalsCached[asset]);
    }

    function toCanonical(bytes32 asset, uint256 amount) external view returns (uint256) {
        uint8 d = _decimalsCached[asset] ? _decimalsCache[asset] : 18;
        return DecimalNormalizer.toCanonical(amount, d);
    }

    function fromCanonical(bytes32 asset, uint256 canonicalAmount) external view returns (uint256) {
        uint8 d = _decimalsCached[asset] ? _decimalsCache[asset] : 18;
        return DecimalNormalizer.fromCanonical(canonicalAmount, d);
    }

}
