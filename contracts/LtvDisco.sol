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

/// @title  STEP BA-7 self-wire surfaces (AAW-R3)
/// @notice The three create-once cross-organ registrations the disco performs
///         for an autonomous asset. Each organ authorises this disco identity.
interface ICdpSelfWire {
    function setAssetToken(bytes32 denom, address token) external;
}

interface ILiqQueueSelfWire {
    function addQueue(bytes32 bidFor, uint256 maxPremium, uint256 bidThreshold, IERC20 collateral) external;
}

interface IEngineSelfWire {
    function setCollateralToken(bytes32 asset, IERC20 token) external;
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

/// @notice R136 — the supply-cap vote (`contracts/DiscoCapVoting.sol`). LtvDisco
///         tells it when a deposit's voting stake, slot or owner changes, so
///         the vote stops counting stake in the transaction it leaves.
interface IDiscoCapVoteHook {
    function onDepositChange(bytes32 asset, bytes32 key, address owner) external;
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
///              user, depositId))` (the slot AT CREATION — the key is an
///              opaque id and stays stable across slot moves). The live slot
///              is `depositSlotOf[key]`.
///           1b. Q83 / R57 (docs/Q83-DISCO-LTV-SLOTS-DESIGN.md): the Rust
///              slot ladder IS on-chain. A deposit's `slot` is its LTV vote
///              in whole percent; each (asset, slot) is its own share pool;
///              the asset's LTV reading is the stake-weighted mean of slot
///              LTVs; a slash empties the highest slot first; revenue is
///              split over slots by first-loss depth. This REVERSES the old
///              "slot data lives off-chain" port-plan decision #4.
///           2. Compound-swap reply chain collapsed to synchronous calls.
///           3. Per-user management DELETED (docs/CURATOR-INCENTIVE-ALIGNMENT.md
///              §6, RULED 2026-08-23): all management moves to wrapper-vault
///              families; the per-deposit `manager` field and its fee machinery
///              are gone from this organ.
///           4. Lower-LTV moves REVERT direct path; intent flow only.
///           6. Per-deposit effective balance = `vt × slot.mbrn / slot.vt`
///              (ERC4626-style per-slot rate, Rust `calculate_base_tokens`).
///              There is no per-asset loss index any more.
///           7. Per-asset freeze blocks every withdrawal path during auction.
///           8. `_assertSlotRate()` runtime hook: a slot's MBRN-per-VT rate
///              may only fall through a bad-debt slash (Rust RATE_ASSURANCE
///              is keyed (asset, slot) too, `state.rs:33-34`).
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
    ///         caps every per-user loop (`_stakeOf`, revenue settlement).
    uint256 public constant MAX_USER_DEPOSITS_PER_ASSET = 100;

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

    /// @notice 25% — management-fee hard cap (Constants.sol). Retained as an
    ///         inert config bound: per-deposit manager fees are DELETED (§6
    ///         RULED 2026-08-23), but `config.maxManagementFee` survives as a
    ///         config field (surfaced by FrontendLens.discoConfig + pervasively
    ///         constructed in tests/deploy) so this cap still validates it.
    uint256 public constant MAX_MANAGEMENT_FEE = MembraneConstants.MAX_MAX_MGT_FEE;

    /// @notice 5% — affiliate-fee hard cap (Constants.sol).
    uint256 public constant MAX_AFFILIATE_FEE = MembraneConstants.MAX_AFFILIATE_FEE;

    // -----------------------------------------------------------------
    // Types — qnt:40-133
    // -----------------------------------------------------------------

    /// @notice qnt:40-50 — per-deposit record. Depositor / revenue destination
    ///         optional (encoded as address(0) for None).
    /// @dev    Audit LTV-Mn-03: legacy `compoundClaims` slot removed (the
    ///         port collapses compound-swap to a synchronous claim path; the
    ///         field was set but never read). The boolean was a wasted slot
    ///         write on every deposit.
    ///         §6 RULED 2026-08-23: the per-deposit `manager` field is DELETED —
    ///         management moves to wrapper-vault families.
    struct BackingDeposit {
        address user;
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
    /// @dev    Q83: `[minLTV, maxLTV]` is the ACTIVE BAND. A deposit or a
    ///         move may only ENTER a slot inside it (Rust `validate_slot_ltv`,
    ///         execute.rs:55-63), and the LTV reading is clamped into it.
    ///         With no queue the default band is slots 1..MAX_DISCO_SLOT, so
    ///         an asset onboarded after the owner renounced still has slots.
    ///         The per-slot pools live in `_slots`.
    struct AssetQueue {
        uint256 minLTV;
        uint256 maxLTV;
        bool exists;
        bool active;
    }

    /// @notice Q83 — one LTV slot of an asset: its own share pool. Port of
    ///         Rust `Slot` (`packages/membrane/src/ltv_disco.rs:437-448`).
    /// @dev    `mbrn / vt` is the slot's rate. A slash lowers `mbrn` only.
    ///         `revPerVt` is the cumulative CDT revenue per vault token
    ///         (REV_PRECISION-scaled); it never resets. `epoch` is bumped when
    ///         a slash wipes the slot, so the old vault tokens stop counting
    ///         and the slot can be used again at a 1:1 rate.
    struct SlotPool {
        uint256 mbrn;
        uint256 vt;
        uint256 revPerVt;
        // `lastRate` and `epoch` share one storage word (a wipe writes both).
        uint192 lastRate;
        uint64 epoch;
    }

    /// @notice Q83 — where a deposit sits: its slot (LTV percent) and the
    ///         slot epoch its vault tokens belong to.
    struct DepositSlot {
        uint8 slot;
        uint64 epoch;
    }

    /// @notice Q83 — the rate-limited LTV reading of an asset.
    /// @dev    `applied` is the reading at `checkpointAt`. It moves towards
    ///         the stake-weighted target by at most MAX_LTV_MOVE_PER_PERIOD
    ///         per LTV_GLIDE_PERIOD_S. `seeded == false` ⇒ no reading (0).
    struct LtvTrack {
        uint128 applied;
        uint64 checkpointAt;
        bool seeded;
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

    /// @notice qnt:147 — request key -> active unstake request.
    mapping(bytes32 => UnstakeRequest) public unstakeRequests;

    /// @notice qnt:151-153 — id -> intent + key -> id.
    mapping(uint256 => LowerLTVIntent) public lowerLTVIntents;
    mapping(bytes32 => uint256) public depositLTVIntent; // 0 ⇒ none
    uint256 public nextLTVIntentId;

    /// @notice Per-asset deposit-id counter for stable key derivation.
    mapping(bytes32 => uint256) public nextDepositId;

    /// @notice Per-asset auction snapshot (BAD_DEBT_WATERFALL §2.1).
    mapping(bytes32 => AssetAuction) public assetAuction;

    /// @notice Per-asset live MBRN total = Σ over slots of `_slots[asset][s].mbrn`.
    ///         (The per-asset `depositLossIndex` is DELETED by Q83: a slash is
    ///         now a per-slot `mbrn` decrement, highest slot first.)
    mapping(bytes32 => uint256) public assetTotalMbrn;

    /// @notice Per-asset comparative-supply numerator (Disco-side input to
    ///         Collateral's currentMaxLTV — AUTONOMOUS_COLLATERAL §1 + §4).
    mapping(bytes32 => uint256) public comparativeSupplyOf;

    /// @notice Per-asset accumulated excess yield routed in by RevenueDistributor.
    mapping(bytes32 => uint256) public excessYieldOf;

    /// @notice Per-asset CUMULATIVE CDT revenue ever booked (addRevenue +
    ///         addExcessYield + sacrifice fold-backs). A counter, not a
    ///         balance: claims are computed from the per-slot `revPerVt`.
    mapping(bytes32 => uint256) public revenuePoolOf;

    /// @notice Per-(user, asset) CUMULATIVE gross CDT revenue claimed.
    mapping(address => mapping(bytes32 => uint256)) public revenueClaimedOf;

    /// @notice Per-asset vault-token total = Σ over slots of the LIVE-epoch
    ///         `vt`. After a slash the slots have different rates, so this
    ///         sum is NOT a stake measure — use `assetTotalMbrn`.
    mapping(bytes32 => uint256) public assetTotalVT;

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

    /// @notice R77 — the time a user's affiliates were last paid out of a
    ///         revenue claim on `asset`. The next claim pays each affiliate
    ///         for the part of `[this, now]` in which it was the user's
    ///         newest affiliate.
    mapping(address => mapping(bytes32 => uint64)) public affiliatePaidAt;

    /// @notice Per-asset minimum-supply floor for `queryAverageLTV`
    ///         (LTV-M-03 / LTVP-M-09). Below this, the function returns 0
    ///         so Collateral falls back to `temp_ltv` instead of believing
    ///         the asset has good Disco coverage from a 1-wei deposit.
    /// @dev    Default 0 means no floor (preserves legacy behavior on test
    ///         fixtures); governance can raise via `assetLtvSupplyFloor`
    ///         config field.
    mapping(bytes32 => uint256) public assetLtvSupplyFloor;

    /// @notice M6: per-user, per-asset VT sitting in an active unstake
    ///         request. Q83: INFORMATIONAL only (raw VT summed across slots).
    ///         Stake reads net `depositPendingVt` per deposit instead, because
    ///         vault tokens of different slots have different rates.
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

    /// @notice The LiqQueue this disco self-wires during autonomous onboarding
    ///         (STEP BA-7). Owner-set via `setLiqQueueContract`, launch-window
    ///         only (dies at renounce). Zero ⇒ the queue leg of BA-7 is skipped.
    address public liqQueueContract;

    // -----------------------------------------------------------------
    // Q83 / R57 — LTV slot state (docs/Q83-DISCO-LTV-SLOTS-DESIGN.md)
    // -----------------------------------------------------------------

    /// @notice Revenue-per-vault-token fixed-point scale.
    uint256 internal constant REV_PRECISION = 1e27;

    /// @notice A slot whose rate falls below 1 MBRN per 1e9 VT after a slash
    ///         is treated as wiped (epoch bump). Bounds vault-token inflation
    ///         per epoch, so `mulRatio` can never overflow on a re-deposit.
    uint256 internal constant SLOT_RATE_FLOOR_INV = 1e9;

    /// @notice asset => slot (LTV percent) => pool.
    mapping(bytes32 => mapping(uint256 => SlotPool)) internal _slots;

    /// @notice asset => bitmap of slots with `mbrn > 0` (bit s ⇔ slot s).
    ///         Lets a slash and a revenue split skip empty slots.
    mapping(bytes32 => uint256) public slotBitmap;

    /// @notice asset => Σ over slots of `slot × mbrn` (percent × wei). The
    ///         numerator of the stake-weighted LTV; kept in step with every
    ///         slot `mbrn` change so the read is one division.
    mapping(bytes32 => uint256) public ltvWeightedMbrn;

    /// @notice deposit key => its live slot and slot epoch.
    mapping(bytes32 => DepositSlot) public depositSlotOf;

    /// @notice deposit key => `revPerVt` of its slot at the last settlement.
    mapping(bytes32 => uint256) internal _depositRevSnap;

    /// @notice deposit key => VT reserved by its active unstake requests.
    mapping(bytes32 => uint256) public depositPendingVt;

    /// @notice asset => slot => epoch => `revPerVt` when that epoch was
    ///         wiped. Lets a wiped deposit still claim revenue it had earned.
    mapping(bytes32 => mapping(uint256 => mapping(uint64 => uint256))) internal _epochEndRevPerVt;

    /// @notice asset => rate-limited LTV reading.
    mapping(bytes32 => LtvTrack) internal _ltvTrack;

    /// @notice unstake request key => MBRN paid when it completed. Wrapper
    ///         vaults book a third-party completion from this exact amount.
    mapping(bytes32 => uint256) public completedUnstakePayout;

    // -----------------------------------------------------------------
    // Errors — typed per style rule 2
    // -----------------------------------------------------------------

    error NotCdp();
    error NotAuction();
    error NotAcquisition();
    error NotRevenueDistributor();
    /// @notice Auth failure on a depositor-only path. (Name retained for
    ///         selector stability; the manager role is DELETED per §6.)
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
    // Q83 — slot errors:
    /// @notice `slot` is not a slot a deposit may enter for `asset`: outside
    ///         1..MAX_DISCO_SLOT, outside the asset's active band, or equal
    ///         to the deposit's current slot on a move.
    error InvalidSlot(bytes32 asset, uint256 slot);
    /// @notice A slot move must take the whole deposit (the deposit key stays
    ///         stable so wrapper vaults keep their handle).
    error PartialMoveUnsupported(uint256 vtRequested, uint256 vtDeposit);
    /// @notice The deposit has VT reserved by an unstake request; a move or
    ///         an owner change would re-price those VT.
    error DepositHasPendingUnstake(bytes32 key);
    /// @notice The deposit's slot was wiped by a slash; it holds no stake.
    error DepositWipedOut(bytes32 key);
    /// @notice The intent names an asset or source slot the deposit is not in.
    error IntentMismatch(bytes32 key);
    // Errors added by the audit remediation pass:
    error AssetQueueExists(bytes32 asset);
    error AssetQueueMissing(bytes32 asset);
    error AssetQueueInactive(bytes32 asset);
    error InvalidLtvRange(uint256 minLTV, uint256 maxLTV);
    error DepositLimitReached(address user, bytes32 asset, uint256 cap);
    error EmissionsVoteLock();
    error LiquidationLockout(uint256 lockoutUntil);
    error AffiliateLimitReached(address user, uint256 cap);
    error AffiliateNotFound(address user, address affiliate);
    error WithdrawalRemainderBelowMinimum(uint256 remaining, uint256 minimum);
    error NotAuthorizedAffiliate(address sender);
    /// @notice REMEDIATION (Pass-B-C-1): the proposed affiliate equals the
    ///         user themselves, which would let a user relabel themselves as
    ///         their own affiliate and recycle the `config.affiliateFee` share
    ///         back to themselves on every `claimRevenueForUser` (drain of the
    ///         affiliate-fee path). Affiliate is contractually a *third party*
    ///         introducing the user to the protocol — the role makes no sense
    ///         when the identities collide.
    error AffiliateSelfRelabel();

    // -----------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------

    event DepositSubmitted(
        bytes32 indexed key,
        bytes32 indexed asset,
        address indexed user,
        uint256 slot,
        uint256 amount,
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
    event RevenueAdded(bytes32 indexed asset, uint256 amount);
    event ExcessYieldAdded(bytes32 indexed asset, uint256 amount);
    event RevenueClaimed(address indexed user, bytes32 indexed asset, uint256 amount);
    event LowerLTVMoveRequested(
        uint256 indexed intentId, bytes32 indexed depositKey, uint256 srcSlot, uint256 dstSlot, uint256 unlockTime
    );
    event LowerLTVMoveExecuted(uint256 indexed intentId, bytes32 indexed depositKey);
    event LowerLTVMoveCancelled(uint256 indexed intentId, bytes32 indexed depositKey);
    event AuctionQueued(bytes32 indexed asset, uint256 residual, uint256 reservedCdt, uint256 snapshot);
    /// @dev Q83: the 4th field was `lossIndexAfter`; it is now the asset's
    ///      live MBRN total after the slash (the loss index is deleted).
    event MBRNSentForSale(bytes32 indexed asset, address indexed buyer, uint256 mbrn, uint256 assetMbrnAfter);
    /// @notice Q83 — `mbrn` was slashed out of `slot`; `wiped` ⇒ the slot's
    ///         epoch was bumped and its old vault tokens are void.
    event SlotSlashed(bytes32 indexed asset, uint256 indexed slot, uint256 mbrn, bool wiped);
    /// @notice Q83 — the LTV reading was (re)seeded at `applied` or dropped.
    event LtvReadingSeeded(bytes32 indexed asset, uint256 applied, bool seeded);
    event AuctionFreezeLifted(bytes32 indexed asset, uint256 reservedCdt, uint256 cdtFulfilled, uint256 shortfall);
    event ComparativeSupplyUpdated(bytes32 indexed asset, uint256 newValue);

    event CdpContractUpdated(address previous, address current);
    event AuctionContractUpdated(address previous, address current);
    event AcquisitionContractUpdated(address previous, address current);
    event RevenueDistributorUpdated(address previous, address current);
    event EmissionsVotingContractUpdated(address previous, address current);
    event LiquidationEngineContractUpdated(address previous, address current);
    event LiqQueueContractUpdated(address previous, address current);
    event PointsSystemContractUpdated(address previous, address current);
    // Audit-remediation events:
    event AssetQueueCreated(bytes32 indexed asset, uint256 minLTV, uint256 maxLTV);
    event AssetQueueRemoved(bytes32 indexed asset);
    event AssetLtvSupplyFloorUpdated(bytes32 indexed asset, uint256 floorValue);
    event DepositUpdated(
        bytes32 indexed depositKey,
        address oldOwner,
        address newOwner,
        address oldRevenueDest,
        address newRevenueDest
    );
    event AffiliateSet(address indexed user, address indexed affiliate, bytes32 label);
    event AffiliateEarnedFee(address indexed affiliate, bytes32 indexed asset, uint256 amount);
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
        // Q83: the floor decides whether the asset has a reading at all —
        // checkpoint before it changes, reseat after.
        _ltvCheckpoint(asset);
        assetLtvSupplyFloor[asset] = floorValue;
        emit AssetLtvSupplyFloorUpdated(asset, floorValue);
        _ltvReseat(asset);
    }

    /// @notice Wire the LiqQueue this disco self-wires during autonomous
    ///         onboarding (STEP BA-7). Owner-only, launch-window only (dies at
    ///         renounce). AAW-R3. LiqQueue must grant this disco reciprocally
    ///         via `LiqQueue.setLtvDiscoContract`.
    function setLiqQueueContract(address liqQueue_) external onlyOwner {
        emit LiqQueueContractUpdated(liqQueueContract, liqQueue_);
        liqQueueContract = liqQueue_;
    }

    // -----------------------------------------------------------------
    // Deposit submission (qnt:297-355)
    // -----------------------------------------------------------------

    /// @notice qnt:297-355 / Rust execute.rs:366-578 SubmitDeposit. Two explicit
    ///         address params per the port plan: `depositor`,
    ///         `revenueDestination` (the `manager` param is DELETED per §6
    ///         RULED 2026-08-23).
    /// @param  slot  Q83: the deposit's LTV vote in WHOLE PERCENT (Rust
    ///               `BackingDepositInput.slot: u8`). Must be a slot the asset
    ///               accepts (see `_requireEnterableSlot`). The MBRN joins the
    ///               slot's own share pool and is first-loss ahead of every
    ///               lower slot.
    /// @dev    `address(0)` ⇒ "None" for the optional fields.
    ///         Vault tokens are minted at the SLOT's rate (Rust
    ///         `calculate_vault_tokens(amount, slot.total_deposit_tokens,
    ///         slot.total_vault_tokens)`, execute.rs:403-407), so a deposit
    ///         into a previously-slashed slot enters 1:1 in effective MBRN
    ///         (LTV-C-02 / LTVP-C-02 — the depositor never eats a historical
    ///         haircut on entry).
    function submitDeposit(
        bytes32 asset,
        uint256 slot,
        uint256 amount,
        address user,
        address revenueDestination
    ) public nonReentrant returns (bytes32 key) {
        // [STEP 1: argument, freeze and slot preconditions]
        // WHY: zero/dust deposits would otherwise pollute the index map.
        if (amount == 0) revert ZeroAmount();
        if (amount < config.minimumDeposit) revert BelowMinimumDeposit(amount, config.minimumDeposit);
        // WHY: the per-asset freeze is the spec invariant that makes the
        // hard-cap enforceable. Deposits during the auction would inflate
        // the snapshot mid-flight (BAD_DEBT_WATERFALL §2.1) and could also
        // step in front of / behind the slot the auction is slashing.
        if (assetAuction[asset].active) revert AssetFrozenForAuction(asset);
        // WHY (Q83): the slot is the LTV vote — it must be a real slot of
        // this asset (Rust `validate_slot_ltv`, execute.rs:399).
        _requireEnterableSlot(asset, slot);
        // [/STEP 1]

        address owner_ = user == address(0) ? msg.sender : user;

        // [STEP 2: checkpoint the LTV reading BEFORE the stake changes, and
        //          snapshot the owner's voting stake for the M6 vote-sync.]
        _ltvCheckpoint(asset);
        uint256 stakeBefore = _stakeOf(owner_, asset, true);
        // [/STEP 2]

        // [STEP 3: per-slot ERC4626-style share mint]
        SlotPool storage p = _slots[asset][slot];
        uint256 vtMinted = _toVt(p, amount);
        if (vtMinted == 0) revert ZeroAmount();
        // [/STEP 3]

        // [STEP 4: write the deposit record + bidirectional indices]
        uint256 id = ++nextDepositId[asset];
        key = keccak256(abi.encode(asset, slot, owner_, id));
        if (backingDeposits[key].exists) revert DepositKeyExists(key);

        backingDeposits[key] = BackingDeposit({
            user: owner_,
            depositor: msg.sender,
            revenueDestination: revenueDestination,
            vaultTokens: vtMinted,
            lastClaimedAt: block.timestamp,
            startTime: block.timestamp,
            exists: true
        });
        assetOfDeposit[key] = asset;
        depositSlotOf[key] = DepositSlot({slot: uint8(slot), epoch: p.epoch});
        // WHY (C2): the deposit earns only revenue booked AFTER it — its
        // snapshot starts at the slot's current accumulator, so it has no
        // claim on revenue earlier depositors accrued (no same-block snipe).
        _depositRevSnap[key] = p.revPerVt;

        // WHY (LTV-Mn-01): cap the per-(user, asset) deposit list — it bounds
        // every per-user loop (`_stakeOf`, revenue settlement). A user that
        // fills the cap can unstake + re-deposit larger to consolidate.
        if (_userDepositKeys[owner_][asset].length >= MAX_USER_DEPOSITS_PER_ASSET) {
            revert DepositLimitReached(owner_, asset, MAX_USER_DEPOSITS_PER_ASSET);
        }
        if (!_userDepositPresent[owner_][asset][key]) {
            _userDepositKeys[owner_][asset].push(key);
            _userDepositPresent[owner_][asset][key] = true;
        }
        // [/STEP 4]

        // [STEP 5: pull MBRN + update the slot pool and the asset totals]
        // CEI: state writes done above; external call (token pull) below.
        mbrn.safeTransferFrom(msg.sender, address(this), amount);

        p.vt += vtMinted;
        assetTotalVT[asset] += vtMinted;
        _setSlotMbrn(asset, slot, p, p.mbrn + amount);

        // M6: stake added ⇒ scale the owner's existing route votes up in
        // proportion (a no-op if they haven't voted).
        _syncVotesToStake(asset, owner_, stakeBefore, stakeBefore + _toMbrn(p, vtMinted));
        // [/STEP 5]

        emit DepositSubmitted(key, asset, owner_, slot, amount, msg.sender, revenueDestination);

        _ltvReseat(asset);
        _assertSlotRate(asset, p);
    }

    /// @notice Owner-only asset queue onboarding (LTVP-M-Major / parity).
    ///         Ports Rust `create_queue` (execute.rs:229-305).
    /// @dev    Q83: stores the ACTIVE BAND (`minLTV`, `maxLTV`, WAD) plus an
    ///         `active` flag. Slots are the whole percents inside the band;
    ///         their pools are created lazily in `_slots` on first deposit
    ///         (Rust builds the vector eagerly, execute.rs:260-266 — same
    ///         slots, no storage for empty ones). Stake already sitting
    ///         outside a newly created band keeps counting (Rust would mark
    ///         it inactive, execute.rs:48-50); the reading is clamped to the
    ///         band instead. Owner-only, so it dies at renounce.
    function createQueue(bytes32 asset, uint256 minLTV, uint256 maxLTV) external onlyOwner {
        // [STEP 1: validate]
        if (assetQueues[asset].exists) revert AssetQueueExists(asset);
        if (minLTV == 0 || minLTV >= maxLTV) revert InvalidLtvRange(minLTV, maxLTV);
        // Bounded by the ABSOLUTE ceiling; the per-asset cap binds at
        // `Collateral.currentMaxLTV` (owner-ruled 2026-09-19).
        if (maxLTV > MembraneConstants.NO_DELAY_LTV_HARD_CAP) revert InvalidLtvRange(minLTV, maxLTV);
        // [/STEP 1]
        // [STEP 2: write. The band clamps the LTV reading, so checkpoint the
        //          reading before the band changes and reseat after.]
        _ltvCheckpoint(asset);
        assetQueues[asset] = AssetQueue({minLTV: minLTV, maxLTV: maxLTV, exists: true, active: true});
        emit AssetQueueCreated(asset, minLTV, maxLTV);
        _ltvReseat(asset);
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
        address affiliate
    ) external returns (uint256 depositId) {
        if (msg.sender != acquisitionContract) revert NotAcquisition();
        // Q83: `Acquisition.submitDeposit` forwards slot 0 (it has no slot
        // input, Acquisition.sol:421). Slot 0 here means "no LTV opinion":
        // the stake joins the slot at the asset's current stake-weighted
        // LTV, so an acquisition-routed deposit never moves the reading.
        if (slot == 0) slot = _neutralSlot(asset);
        // Acquisition is the depositor (clawback-eligible per qnt:1056-1149).
        submitDeposit(asset, slot, amount, recipient, address(0));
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

    /// @notice qnt:357-392 / Rust execute.rs:583-696 RequestUnstake.
    /// @dev    [STEP 1] auth + freeze precondition;
    ///         [STEP 2] LTVP-M-01 fix — block if user has active emissions
    ///                  voting weight (only enforced when oracle wired);
    ///         [STEP 3] LTVP-Mn-01 — auto-claim revenue before recording
    ///                  the request so unstaking users do not lose pending
    ///                  revenue (Rust execute.rs:644-662);
    ///         [STEP 4] write the request and emit.
    ///         Q83: the stake stays in its slot — it keeps voting for the
    ///         slot's LTV and stays first-loss there — until `completeUnstake`.
    function requestUnstake(bytes32 depositKey, uint256 vtAmount)
        external
        nonReentrant
        returns (bytes32 requestKey)
    {
        // [STEP 1]
        BackingDeposit storage d = backingDeposits[depositKey];
        if (!d.exists) revert DepositMissing(depositKey);
        // WHY: the deposit's owner is the sole authorizer here (Rust
        // execute.rs:600-603).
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
        _claimRevenueInternal(d.user, asset);
        // [/STEP 3]

        // [STEP 4: write the unstake row]
        uint256 unlockTs = block.timestamp + config.unstakingPeriod;
        uint256 expireTs = unlockTs + config.unstakeExecutionWindow;
        // R139: the counter makes every key its own. The key was a hash of
        // (deposit, caller, block time), so two requests on one deposit in
        // one block shared a key: the second row overwrote the first, both
        // reservations stayed, and one could never be released. A second
        // request in the same block is still ACCEPTED (no new revert). No
        // code rebuilds a key: every consumer takes it from this return
        // value or from `UnstakeRequested`.
        requestKey =
            keccak256(abi.encode("unstake", depositKey, msg.sender, block.timestamp, ++_unstakeRequestNonce));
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
        //          completion). Reserve `vtAmount` on the deposit and scale
        //          the user's route votes down by the effective-stake ratio.]
        {
            uint256 stakeBefore = _stakeOf(msg.sender, asset, true);
            depositPendingVt[depositKey] += vtAmount;
            pendingUnstakeVt[msg.sender][asset] += vtAmount;
            _syncVotesToStake(asset, msg.sender, stakeBefore, _stakeOf(msg.sender, asset, true));
        }
        // [/STEP 5]

        // [STEP 6: R136 — the reserved stake leaves the supply-cap vote now.]
        _capVoteSync(asset, depositKey, msg.sender);
        // [/STEP 6]
    }

    /// @notice qnt:399-469 / Rust execute.rs:699-876 CompleteUnstake —
    ///         permissionless within the window.
    /// @dev    Audit fixes wired here:
    ///         - [STEP 2] LTVP-M-02 — block within `unstakingPeriod` of the
    ///           asset's last liquidation event.
    ///         - [STEP 4] LTVP-Mn-03 — reject partial-withdrawal remainders
    ///           that would leave the deposit below `config.minimumDeposit`
    ///           (mirrors Rust execute.rs:781-791).
    ///         Q83: the payout is priced at the deposit's SLOT rate (Rust
    ///         `calculate_base_tokens` on the slot, execute.rs:746-751). A
    ///         deposit whose slot was wiped pays 0 and is removed.
    function completeUnstake(bytes32 requestKey) external nonReentrant {
        // [STEP 1: window + freeze precondition]
        UnstakeRequest storage r = unstakeRequests[requestKey];
        if (!r.active) revert UnstakeRequestMissing(requestKey);
        if (block.timestamp < r.unlockTime || block.timestamp > r.expireTime) {
            revert UnstakeWindowNotOpen(block.timestamp, r.unlockTime, r.expireTime);
        }

        bytes32 dkey = r.depositKey;
        BackingDeposit storage d = backingDeposits[dkey];
        bytes32 asset = _assetForDeposit(dkey, d);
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

        address user = r.user;
        uint256 requestedVt = r.vaultTokens;

        // [STEP 2b: settle revenue while the deposit still holds its VT
        //           (Rust auto-claims here, execute.rs:729-739), and
        //           checkpoint the LTV reading before the stake leaves.]
        _claimRevenueInternal(d.user, asset);
        _ltvCheckpoint(asset);
        // [/STEP 2b]

        // [STEP 3: burn VTs + compute payout at the slot rate]
        DepositSlot memory ds = depositSlotOf[dkey];
        SlotPool storage p = _slots[asset][ds.slot];
        bool live = p.epoch == ds.epoch;
        uint256 payoutMbrn;
        if (live) {
            uint256 burnVt = requestedVt > d.vaultTokens ? d.vaultTokens : requestedVt;
            payoutMbrn = _toMbrn(p, burnVt);
            d.vaultTokens -= burnVt;
            p.vt -= burnVt;
            assetTotalVT[asset] -= burnVt;
            _setSlotMbrn(asset, ds.slot, p, p.mbrn - payoutMbrn);
        } else {
            // The slot was wiped by a slash after this deposit entered: its
            // vault tokens are void. Nothing to pay; drop the record.
            d.vaultTokens = 0;
        }
        // [/STEP 3]

        bool drain = d.vaultTokens == 0;

        // [STEP 3b: M6 — the request is consumed: release its pending
        //           reservation and clamp the owner's votes to the now-reduced
        //           effective stake. Votes were already scaled down at
        //           requestUnstake time; this handles any over-request remainder
        //           and guarantees `_voterTotalWeight <= _voterStake` on exit.]
        depositPendingVt[dkey] = _sat(depositPendingVt[dkey], requestedVt);
        pendingUnstakeVt[user][asset] = _sat(pendingUnstakeVt[user][asset], requestedVt);
        if (_voterTotalWeight(asset, d.user) > _voterStake(asset, d.user)) {
            _clearVoterVotes(asset, d.user);
            _recomputeActiveSet(asset);
        }
        // [/STEP 3b]

        // [STEP 4: LTVP-Mn-03 — minimum-deposit remainder check]
        // WHY: prevents dust deposits that bypass the minimum threshold.
        // The drain case is exempt (the deposit row is removed). The
        // remainder check uses the effective balance, not the raw VT.
        if (!drain) {
            uint256 remainingMbrn = _toMbrn(p, d.vaultTokens);
            if (remainingMbrn < config.minimumDeposit) {
                revert WithdrawalRemainderBelowMinimum(remainingMbrn, config.minimumDeposit);
            }
        }
        // [/STEP 4]

        delete unstakeRequests[requestKey];
        completedUnstakePayout[requestKey] = payoutMbrn;

        if (drain) {
            _removeDeposit(asset, dkey);
        }
        if (payoutMbrn > 0) mbrn.safeTransfer(user, payoutMbrn);

        emit UnstakeCompleted(requestKey, dkey, user, payoutMbrn);

        _ltvReseat(asset);
        if (live) _assertSlotRate(asset, p);
        // R136: a removed deposit reads as owner zero (its row was deleted).
        _capVoteSync(asset, dkey, d.user);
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
        _releaseUnstakeRequest(requestKey, r);
        emit UnstakeCancelled(requestKey, user);
    }

    /// @dev Delete an un-completed unstake request and give back what it
    ///      took at `requestUnstake` time. The ONE place a request is removed
    ///      without a payout: the owner's cancel and the permissionless prune
    ///      of an expired request (R138) both end here, so neither can drop
    ///      the row and keep its reservation.
    ///      M6: release the reservation and scale the owner's route votes
    ///      back up. Guarded on the deposit still existing (a drained deposit
    ///      has no stake to restore, and its reservation went with it).
    function _releaseUnstakeRequest(bytes32 requestKey, UnstakeRequest storage r) private {
        address user = r.user;
        bytes32 depositKey = r.depositKey;
        uint256 vtAmount = r.vaultTokens;
        BackingDeposit storage d = backingDeposits[depositKey];
        delete unstakeRequests[requestKey];

        if (d.exists) {
            bytes32 asset = _assetForDeposit(depositKey, d);
            uint256 stakeBefore = _stakeOf(d.user, asset, true);
            depositPendingVt[depositKey] = _sat(depositPendingVt[depositKey], vtAmount);
            pendingUnstakeVt[user][asset] = _sat(pendingUnstakeVt[user][asset], vtAmount);
            _syncVotesToStake(asset, d.user, stakeBefore, _stakeOf(d.user, asset, true));
            // R136: the released stake counts in the supply-cap vote again.
            _capVoteSync(asset, depositKey, d.user);
        }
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

        // Settle the recipient's revenue while the VT still exists, then
        // checkpoint the LTV reading before the stake leaves.
        _claimRevenueInternal(d.user, asset);
        _ltvCheckpoint(asset);

        DepositSlot memory ds = depositSlotOf[depositKey];
        SlotPool storage p = _slots[asset][ds.slot];
        bool live = p.epoch == ds.epoch;
        uint256 payoutMbrn;
        if (live) {
            uint256 burnVt = vtAmount > d.vaultTokens ? d.vaultTokens : vtAmount;
            payoutMbrn = _toMbrn(p, burnVt);
            d.vaultTokens -= burnVt;
            p.vt -= burnVt;
            assetTotalVT[asset] -= burnVt;
            _setSlotMbrn(asset, ds.slot, p, p.mbrn - payoutMbrn);
        } else {
            d.vaultTokens = 0; // slot wiped — nothing left to claw back
        }

        if (d.vaultTokens == 0) _removeDeposit(asset, depositKey);

        if (payoutMbrn > 0) mbrn.safeTransfer(msg.sender, payoutMbrn);

        emit AcquisitionUnstaked(depositKey, msg.sender, payoutMbrn);

        _ltvReseat(asset);
        if (live) _assertSlotRate(asset, p);
        // R136: the clawed-back stake leaves the supply-cap vote now.
        _capVoteSync(asset, depositKey, d.user);
    }

    // -----------------------------------------------------------------
    // MoveDeposit (higher-LTV: direct; lower-LTV: intent flow)
    // -----------------------------------------------------------------

    /// @notice qnt:533-572 / Rust execute.rs:923-1108 MoveDeposit. A move to a
    ///         HIGHER slot is immediate: the stake leaves its slot pool at
    ///         that pool's rate and joins the new pool at the new pool's rate.
    ///         A move to a LOWER slot REVERTS here — it must use
    ///         `requestLowerLTVMove` → `executeLowerLTVMove`.
    /// @dev    Q83: this is a REAL move (it was an event-only stub). The
    ///         direction is derived from the stored slot — the caller's
    ///         `isLowerLTV` flag is kept for ABI stability and can only make
    ///         the call stricter. Whole-deposit only (Rust can split; the port
    ///         keeps the deposit key stable for wrapper vaults). The mover is
    ///         first-loss at the higher slot from this block on; the LTV
    ///         reading itself only moves at the glide rate.
    function moveDeposit(bytes32 depositKey, uint256 newSlot, bool isLowerLTV) external nonReentrant {
        BackingDeposit storage d = backingDeposits[depositKey];
        if (!d.exists) revert DepositMissing(depositKey);
        if (msg.sender != d.user) revert NotOwnerOrManager();
        bytes32 asset = _assetForDeposit(depositKey, d);
        uint256 cur = depositSlotOf[depositKey].slot;
        if (isLowerLTV || newSlot < cur) revert LowerLTVMoveDirectForbidden();
        if (newSlot == cur) revert InvalidSlot(asset, newSlot);
        // Moving up supersedes a pending lower-LTV intent on the same deposit.
        _dropIntentOf(depositKey);
        _moveDepositSlot(asset, depositKey, d, newSlot);
        emit DepositMoved(depositKey, newSlot);
    }

    /// @notice qnt:1181-1225 RequestLowerLTVMove. Starts the switching period
    ///         for a move of the WHOLE deposit to a lower slot.
    /// @dev    Q83: until `executeLowerLTVMove`, the stake stays in `srcSlot`
    ///         for BOTH the LTV average and the slash order (Quint
    ///         `querier_current_ltv`, qnt:243-257) — a staker cannot step out
    ///         of first-loss ahead of a slash. `vtAmount` must be 0 (= all) or
    ///         cover the whole deposit. One intent per deposit: a new request
    ///         replaces the old one (qnt:1179-1180).
    function requestLowerLTVMove(bytes32 depositKey, bytes32 asset, uint256 srcSlot, uint256 dstSlot, uint256 vtAmount)
        external
        nonReentrant
        returns (uint256 intentId)
    {
        BackingDeposit storage d = backingDeposits[depositKey];
        if (!d.exists) revert DepositMissing(depositKey);
        if (msg.sender != d.user) revert NotOwnerOrManager();
        if (assetOfDeposit[depositKey] != asset || depositSlotOf[depositKey].slot != srcSlot) {
            revert IntentMismatch(depositKey);
        }
        if (dstSlot >= srcSlot) revert InvalidSlot(asset, dstSlot);
        _requireEnterableSlot(asset, dstSlot);
        if (vtAmount != 0 && vtAmount < d.vaultTokens) revert PartialMoveUnsupported(vtAmount, d.vaultTokens);

        _dropIntentOf(depositKey);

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
            vtAmount: d.vaultTokens,
            createdAt: block.timestamp,
            unlockTime: unlockTs,
            expireTime: expireTs,
            active: true
        });
        depositLTVIntent[depositKey] = intentId;
        emit LowerLTVMoveRequested(intentId, depositKey, srcSlot, dstSlot, unlockTs);
    }

    /// @notice qnt:1228-1261 ExecuteLowerLTVMove — permissionless within the
    ///         window. Q83: this is where the stake actually changes slot.
    /// @dev    Blocked while the asset's bad-debt auction is active (the same
    ///         freeze as an unstake): a pending lower move must not carry
    ///         stake out of the slot the auction is slashing.
    function executeLowerLTVMove(uint256 intentId) external nonReentrant {
        LowerLTVIntent storage i = lowerLTVIntents[intentId];
        if (!i.active) revert IntentMissing(intentId);
        if (block.timestamp < i.unlockTime || block.timestamp > i.expireTime) {
            revert IntentWindowNotOpen(block.timestamp, i.unlockTime, i.expireTime);
        }
        bytes32 dk = i.depositKey;
        uint256 dstSlot = i.dstSlot;
        uint256 srcSlot = i.srcSlot;
        delete lowerLTVIntents[intentId];
        delete depositLTVIntent[dk];

        BackingDeposit storage d = backingDeposits[dk];
        // The deposit may have been fully unstaked during the wait: the
        // intent is then just cleared.
        if (d.exists) {
            bytes32 asset = assetOfDeposit[dk];
            if (depositSlotOf[dk].slot != srcSlot) revert IntentMismatch(dk);
            _moveDepositSlot(asset, dk, d, dstSlot);
            emit DepositMoved(dk, dstSlot);
        }
        emit LowerLTVMoveExecuted(intentId, dk);
    }

    /// @notice qnt:1264-1300 CancelLowerLTVMove.
    function cancelLowerLTVMove(uint256 intentId) external nonReentrant {
        LowerLTVIntent storage i = lowerLTVIntents[intentId];
        if (!i.active) revert IntentMissing(intentId);
        BackingDeposit storage d = backingDeposits[i.depositKey];
        if (msg.sender != d.user) revert NotOwnerOrManager();
        bytes32 dk = i.depositKey;
        delete lowerLTVIntents[intentId];
        delete depositLTVIntent[dk];
        emit LowerLTVMoveCancelled(intentId, dk);
    }

    /// @dev Q83: clear the active lower-LTV intent of `depositKey`, if any.
    ///      `depositLTVIntent` maps to id 0 both for "none" and for the first
    ///      intent ever, so the intent row itself is the source of truth.
    function _dropIntentOf(bytes32 depositKey) internal {
        uint256 id = depositLTVIntent[depositKey];
        LowerLTVIntent storage it = lowerLTVIntents[id];
        if (it.active && it.depositKey == depositKey) {
            delete lowerLTVIntents[id];
            delete depositLTVIntent[depositKey];
            emit LowerLTVMoveCancelled(id, depositKey);
        }
    }

    /// @dev Q83: move the WHOLE deposit `key` to `newSlot`. Port of the Rust
    ///      slot rebalance (execute.rs:986-1003, :1062-1074): base tokens out
    ///      of the source pool at its rate, vault tokens minted in the
    ///      destination pool at its rate.
    ///      [STEP MV-1] preconditions: not frozen, destination enterable, no
    ///                  pending unstake on the deposit (its VT are re-priced),
    ///                  deposit not wiped.
    ///      [STEP MV-2] settle the owner's revenue (Rust auto-claims on a
    ///                  move, execute.rs:959-975) and checkpoint the LTV
    ///                  reading BEFORE the slot totals change.
    ///      [STEP MV-3] burn in the source pool, mint in the destination pool.
    ///      [STEP MV-4] re-point the deposit; reseat the reading; rate hooks.
    function _moveDepositSlot(bytes32 asset, bytes32 key, BackingDeposit storage d, uint256 newSlot) internal {
        // [STEP MV-1]
        if (assetAuction[asset].active) revert AssetFrozenForAuction(asset);
        _requireEnterableSlot(asset, newSlot);
        if (depositPendingVt[key] != 0) revert DepositHasPendingUnstake(key);
        DepositSlot memory ds = depositSlotOf[key];
        SlotPool storage ps = _slots[asset][ds.slot];
        if (ps.epoch != ds.epoch) revert DepositWipedOut(key);
        // [/STEP MV-1]

        // [STEP MV-2]
        _claimRevenueInternal(d.user, asset);
        _ltvCheckpoint(asset);
        // [/STEP MV-2]

        // [STEP MV-3]
        uint256 vt = d.vaultTokens;
        uint256 moved = _toMbrn(ps, vt);
        ps.vt -= vt;
        _setSlotMbrn(asset, ds.slot, ps, ps.mbrn - moved);

        SlotPool storage pd = _slots[asset][newSlot];
        uint256 newVt = _toVt(pd, moved);
        if (newVt == 0) revert ZeroAmount();
        pd.vt += newVt;
        _setSlotMbrn(asset, newSlot, pd, pd.mbrn + moved);
        assetTotalVT[asset] = assetTotalVT[asset] - vt + newVt;
        // [/STEP MV-3]

        // [STEP MV-4]
        d.vaultTokens = newVt;
        depositSlotOf[key] = DepositSlot({slot: uint8(newSlot), epoch: pd.epoch});
        _depositRevSnap[key] = pd.revPerVt;

        _ltvReseat(asset);
        _assertSlotRate(asset, ps);
        _assertSlotRate(asset, pd);
        // R136: the supply-cap vote keeps its sums per slot. Move this
        // deposit's part from the old slot's sums to the new slot's.
        _capVoteSync(asset, key, d.user);
        // [/STEP MV-4]
    }

    // -----------------------------------------------------------------
    // Revenue (qnt:678-718, 860-913)
    // -----------------------------------------------------------------

    /// @notice qnt:684-718 / Rust execute.rs:1201-1292 AddRevenue. Callable
    ///         only by RevenueDistributor. Q83: the CDT is split over the
    ///         asset's slots at once (`_distributeRevenue`), as in Rust.
    // REENTRANCY: intra-protocol callback gated by NotRevenueDistributor; nonReentrant would deadlock the cascade
    function addRevenue(bytes32 asset, uint256 amount) external {
        if (msg.sender != revenueDistributor) revert NotRevenueDistributor();
        if (amount == 0) revert ZeroAmount();
        // Refuse revenue nobody can ever claim — see `NoClaimantsForAsset`.
        // Split BEFORE the pull: the split only reads and writes slot state.
        if (!_distributeRevenue(asset, amount)) revert NoClaimantsForAsset(asset);
        cdt.safeTransferFrom(msg.sender, address(this), amount);
        revenuePoolOf[asset] += amount;
        emit RevenueAdded(asset, amount);
    }

    /// @notice Q83 — split `amount` CDT of revenue over the slots of `asset`.
    /// @dev    Port of Rust `calculate_slot_weights` + the `add_revenue` loop
    ///         (execute.rs:133-204, :1230-1283) with ONE deliberate change,
    ///         flagged in the memo §6 as an owner decision:
    ///
    ///         Rust weights a SLOT by `1 / sqrt(deposits_above + avg_slot)`,
    ///         whatever the slot holds. A minimum deposit placed alone in a
    ///         slot above everyone else then takes a full slot weight (the
    ///         largest one) for dust — and one dust slot per empty percent
    ///         takes most of the revenue. The port keeps the Rust curve
    ///         (pay ∝ 1/sqrt of the stake that is slashed before you) but
    ///         applies it PER TOKEN, i.e. it pays a slot the integral of that
    ///         curve over the depth the slot occupies:
    ///
    ///             share(slot) = (sqrt(above + mbrn) − sqrt(above)) / sqrt(total)
    ///
    ///         `above` = MBRN in higher (first-loss) slots. The terms
    ///         telescope, so the shares sum to at most `amount`, a slot's
    ///         share depends only on WHERE its stake sits in the loss order
    ///         (splitting or merging slots changes nothing), and a dust slot
    ///         earns dust. With one occupied slot the share is exactly
    ///         `amount` — the old pro-rata result.
    ///
    ///         Gas: two passes over the occupied slots (≤ MAX_DISCO_SLOT).
    ///         Rounding dust stays in the contract, un-booked (floor).
    /// @return ok false ⇔ no slot has live vault tokens (nothing was booked).
    function _distributeRevenue(bytes32 asset, uint256 amount) internal returns (bool ok) {
        uint256 bm = slotBitmap[asset];
        // [STEP DR-1: total claimable depth = MBRN in slots that have VT.]
        uint256 total;
        for (uint256 sl = MembraneConstants.MAX_DISCO_SLOT; sl >= 1; --sl) {
            if (bm & (1 << sl) == 0) continue;
            SlotPool storage p = _slots[asset][sl];
            if (p.vt != 0) total += p.mbrn;
        }
        if (total == 0) return false;
        // [/STEP DR-1]

        // [STEP DR-2: walk from the first-loss (highest) slot down.]
        uint256 sqrtTotal = MembraneMath.isqrt(total);
        uint256 above;
        uint256 sqrtAbove;
        for (uint256 sl = MembraneConstants.MAX_DISCO_SLOT; sl >= 1; --sl) {
            if (bm & (1 << sl) == 0) continue;
            SlotPool storage p = _slots[asset][sl];
            if (p.vt == 0) continue;
            above += p.mbrn;
            uint256 sqrtBelow = MembraneMath.isqrt(above);
            uint256 share = MembraneMath.mulRatio(amount, sqrtBelow - sqrtAbove, sqrtTotal);
            sqrtAbove = sqrtBelow;
            if (share != 0) p.revPerVt += MembraneMath.mulRatio(share, REV_PRECISION, p.vt);
        }
        // [/STEP DR-2]
        return true;
    }

    /// @notice Q83 — the revenue share (WAD, of the next `addRevenue`) each
    ///         occupied slot of `asset` would receive. Rust `GetSlotWeights`.
    function slotRevenueWeights(bytes32 asset)
        external
        view
        returns (uint256[] memory slotIds, uint256[] memory weights)
    {
        uint256 bm = slotBitmap[asset];
        uint256 n;
        uint256 total;
        for (uint256 sl = MembraneConstants.MAX_DISCO_SLOT; sl >= 1; --sl) {
            if (bm & (1 << sl) == 0 || _slots[asset][sl].vt == 0) continue;
            ++n;
            total += _slots[asset][sl].mbrn;
        }
        slotIds = new uint256[](n);
        weights = new uint256[](n);
        if (n == 0) return (slotIds, weights);
        uint256 sqrtTotal = MembraneMath.isqrt(total);
        uint256 above;
        uint256 sqrtAbove;
        uint256 k;
        for (uint256 sl = MembraneConstants.MAX_DISCO_SLOT; sl >= 1; --sl) {
            if (bm & (1 << sl) == 0 || _slots[asset][sl].vt == 0) continue;
            above += _slots[asset][sl].mbrn;
            uint256 sqrtBelow = MembraneMath.isqrt(above);
            slotIds[k] = sl;
            weights[k] = MembraneMath.mulRatio(
                MembraneConstants.DECIMAL_FRACTIONAL, sqrtBelow - sqrtAbove, sqrtTotal
            );
            sqrtAbove = sqrtBelow;
            ++k;
        }
    }

    /// @notice qnt:867-913 / Rust execute.rs:1506-1750 ClaimRevenueForUser.
    /// @dev    Audit LTVP-M-06 fix — affiliate-fee split and points-system
    ///         best-effort credit. Per-deposit manager fees are DELETED (§6
    ///         RULED 2026-08-23), so the flow is STEP 1 → affiliates →
    ///         depositor residual → sacrifice fold-back.
    ///
    ///         [STEP 1] settle every deposit of the user under the asset
    ///                  against its slot's revenue accumulator (Q83: Rust
    ///                  `claim_revenue_for_deposit`, execute.rs:1422-1477 —
    ///                  the per-event ledger is folded into one accumulator
    ///                  per slot).
    ///         [STEP 2] deduct user's affiliate split.
    ///         [STEP 3] transfer residual to revenue-destination (or user).
    ///         [STEP 3.5] fold sacrificed fees back as new revenue.
    ///
    ///         PORT NOTE: the compound-swap path is omitted (port plan
    ///         decision #2 + audit LTV-Mn-03).
    function claimRevenueForUser(address user, bytes32 asset)
        external
        nonReentrant
        returns (uint256 paid)
    {
        paid = _claimRevenueInternal(user, asset);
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

    /// @notice Q83 — CDT revenue a deposit has earned and not yet settled.
    /// @dev    `vt × (acc − snapshot) / REV_PRECISION`. For a deposit whose
    ///         slot was wiped, `acc` is the accumulator at the wipe: it keeps
    ///         what it earned before the slash and earns nothing after.
    function _pendingRevenue(bytes32 asset, bytes32 key) internal view returns (uint256 pending, uint256 acc) {
        DepositSlot memory ds = depositSlotOf[key];
        SlotPool storage p = _slots[asset][ds.slot];
        acc = p.epoch == ds.epoch ? p.revPerVt : _epochEndRevPerVt[asset][ds.slot][ds.epoch];
        uint256 snap = _depositRevSnap[key];
        if (acc > snap) {
            pending = MembraneMath.mulRatio(backingDeposits[key].vaultTokens, acc - snap, REV_PRECISION);
        }
    }

    /// @notice Q83 — gross CDT revenue `user` could claim under `asset` right
    ///         now (before the affiliate split and fee sacrifice). Consumed by
    ///         `FrontendLens.previewClaimRevenue`.
    function pendingRevenueOf(address user, bytes32 asset) external view returns (uint256 total) {
        bytes32[] storage keys = _userDepositKeys[user][asset];
        uint256 n = keys.length;
        for (uint256 i = 0; i < n; ++i) {
            (uint256 pending,) = _pendingRevenue(asset, keys[i]);
            total += pending;
        }
    }

    /// @dev Heavy-lift claim logic, callable from `claimRevenueForUser` AND
    ///      from the auto-claim hooks in requestUnstake / completeUnstake /
    ///      acquisitionUnstake / slot moves / updateDeposit. Bounded by
    ///      MAX_USER_DEPOSITS_PER_ASSET.
    function _claimRevenueInternal(address user, bytes32 asset)
        internal
        returns (uint256 userAmount)
    {
        // [STEP 1: settle each deposit against its slot accumulator]
        uint256 claimed;
        {
            bytes32[] storage keys = _userDepositKeys[user][asset];
            uint256 n = keys.length;
            for (uint256 i = 0; i < n; ++i) {
                bytes32 k = keys[i];
                (uint256 pending, uint256 acc) = _pendingRevenue(asset, k);
                _depositRevSnap[k] = acc;
                backingDeposits[k].lastClaimedAt = block.timestamp;
                claimed += pending;
            }
        }
        if (claimed == 0) return 0;
        revenueClaimedOf[user][asset] += claimed;
        // [/STEP 1]

        // Fee-sacrifice accumulator (owner design 2026-08-20): every leg
        // pays `(1 - r)` of its fee and the forgone `r` share is folded
        // back into `revenuePoolOf[asset]` after STEP 3, boosting every
        // depositor of the asset. Points awards keep passing the FULL fee
        // — the PointsSystem applies the `(1 + r)` multiplier internally
        // off the same election state, so boost and sacrifice can never
        // diverge within the transaction.
        uint256 sacrificed;

        // [STEP 2: affiliate-fee split, by TIME AFFILIATED (R77).]
        // WHY (LTVP-M-07): Rust `split_affiliate_fee`
        // (membrane-core ltv_disco/src/execute.rs:2243-2285) pays each
        // affiliate for the time it was the user's active affiliate in the
        // claim period: affiliate i from its own `time_affiliated` to the
        // next affiliate's. `update_affiliates` (:2288-2313) then wipes the
        // time of every affiliate but the newest, so an affiliate that was
        // replaced earns nothing in later periods.
        // The port split the pool EQUALLY over every listed affiliate, for
        // ever: one replaced a year ago still took an equal share.
        // HERE: the period is `[max(first affiliate's time, last payout on
        // this asset), now]`. Affiliate i is paid for the part of the period
        // between its own time and the next affiliate's. The list is kept in
        // time order (`setAffiliate` appends, `removeAffiliate` keeps order).
        // The shares sum to at most the pool; the user keeps the rounding.
        // A period of zero length (a claim in the block of the last payout,
        // or of the first affiliation) pays the NEWEST affiliate, which is
        // the limit of the rule. Loop bounded by AFFILIATE_LIMIT.
        uint256 affiliateTaken;
        {
            AffiliateData[] storage affs = _affiliates[user];
            uint256 m = affs.length;
            if (m > 0 && config.affiliateFee > 0) {
                uint256 affPool = MembraneMath.mulRatio(claimed, config.affiliateFee, MembraneConstants.DECIMAL_FRACTIONAL);
                if (affPool > 0) {
                    uint256 start = affiliatePaidAt[user][asset];
                    if (affs[0].timeAffiliated > start) start = affs[0].timeAffiliated;
                    uint256 span = block.timestamp - start;
                    affiliatePaidAt[user][asset] = uint64(block.timestamp);
                    for (uint256 i = 0; i < m; ++i) {
                        uint256 each;
                        if (span == 0) {
                            if (i + 1 == m) each = affPool;
                        } else {
                            uint256 from = affs[i].timeAffiliated;
                            if (from < start) from = start;
                            uint256 to = block.timestamp;
                            if (i + 1 < m) {
                                to = affs[i + 1].timeAffiliated;
                                if (to < start) to = start;
                            }
                            if (to > from) each = MembraneMath.mulRatio(affPool, to - from, span);
                        }
                        if (each == 0) continue;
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
        // [/STEP 2]

        // [STEP 3: residual to user (or revenueDestination if all of the
        // user's deposits share one).]
        userAmount = claimed > affiliateTaken ? claimed - affiliateTaken : 0;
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
            // may be a contract. Best-effort, same pattern as the affiliate
            // credit in STEP 2.
            if (pointsSystemContract != address(0)) {
                try IPointsAwardable(pointsSystemContract).awardLenderRevenue(user, userAmount) {}
                catch {
                    emit PointsCreditFailed(user, userAmount, false);
                }
            }
        }
        // [/STEP 3]

        // [STEP 3.5: fold sacrificed fees back into the asset's revenue —
        // this is the "give up fees to boost others' yield" leg. Booked
        // AFTER this claim settled, as fresh revenue split over the slots
        // (donation semantics — the sacrificer earns back only their own
        // slice of it on a later claim). If no slot has live vault tokens
        // the CDT stays in the contract, un-booked.]
        if (sacrificed > 0) {
            if (_distributeRevenue(asset, sacrificed)) revenuePoolOf[asset] += sacrificed;
            emit RevenueSacrificed(asset, sacrificed);
        }
        // [/STEP 3.5]

        emit RevenueClaimed(user, asset, userAmount);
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
        // [STEP 1: split over the slots (Q83) — reverts the whole call when
        //          no slot has live vault tokens.]
        if (!_distributeRevenue(asset, amount)) revert NoClaimantsForAsset(asset);
        // [STEP 2: PULL CDT — symmetric with addRevenue.]
        cdt.safeTransferFrom(msg.sender, address(this), amount);
        // [STEP 3: cumulative counters.]
        excessYieldOf[asset] += amount;
        revenuePoolOf[asset] += amount;
        emit ExcessYieldAdded(asset, amount);
    }

    /// @notice ILtvDiscoMbrnYield — Auction routes MBRN-yield surplus back
    ///         to Disco depositors. Ports Rust `add_deposit_token_revenue`
    ///         (execute.rs:1295-1359).
    /// @dev    LTVP-M-05 fix. Pulls MBRN and credits it to the asset's slots
    ///         pro-rata to their MBRN (Rust execute.rs:1348-1351), WITHOUT
    ///         minting vault tokens, so every slot's rate goes UP (positive
    ///         rate event = yield to depositors). Pro-rata keeps the
    ///         stake-weighted LTV unchanged. With no live stake under the
    ///         asset the MBRN is pulled and left un-booked (there is no
    ///         depositor to credit — the pre-Q83 code booked it to a pool
    ///         nobody could exit from).
    function addDepositTokenRevenue(bytes32 asset, uint256 amount) external nonReentrant {
        if (msg.sender != auctionContract) revert NotAuction();
        if (amount == 0) revert ZeroAmount();
        // [STEP 1: pull MBRN from Auction.]
        mbrn.safeTransferFrom(msg.sender, address(this), amount);
        // [STEP 2: credit each OWNED slot (one with live vault tokens) its
        //          pro-rata share; the last owned slot takes the rounding
        //          remainder so the sum is exact (Σ slot mbrn == assetTotalMbrn
        //          stays an equality). A slot holding only sub-dust residue
        //          from a wipe has no owner — crediting it would hand the
        //          yield to whoever deposits there next.]
        uint256 bm = slotBitmap[asset];
        uint256 owned;
        for (uint256 sl = MembraneConstants.MAX_DISCO_SLOT; sl >= 1; --sl) {
            if (bm & (1 << sl) == 0) continue;
            SlotPool storage p = _slots[asset][sl];
            if (p.vt != 0) owned += p.mbrn;
        }
        if (owned != 0) {
            _ltvCheckpoint(asset);
            uint256 left = amount;
            uint256 seen;
            for (uint256 sl = MembraneConstants.MAX_DISCO_SLOT; sl >= 1 && left != 0; --sl) {
                if (bm & (1 << sl) == 0) continue;
                SlotPool storage p = _slots[asset][sl];
                if (p.vt == 0) continue;
                seen += p.mbrn;
                uint256 share = seen == owned ? left : MembraneMath.mulRatio(amount, p.mbrn, owned);
                if (share > left) share = left;
                left -= share;
                _setSlotMbrn(asset, sl, p, p.mbrn + share);
            }
            _ltvReseat(asset);
        }
        emit DepositTokenRevenueAdded(asset, amount);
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

        // [STEP 2b: R137 — nothing to reserve ⇒ no auction row and NO freeze]
        // WHY: the freeze is lifted only by the Auction, when the sale that
        // STEP 4 opens ends (`clearBadDebtFreeze`). STEP 4 opens a sale only
        // for a reservation above 0. With no MBRN under the asset (or a
        // residual of 0) the old code froze the asset here with no sale
        // behind it, so nothing could ever lift the freeze and nobody could
        // stake under the asset again. The caller gets 0 and the Cdp's
        // waterfall passes the whole residual on to the next sink. The row
        // of an earlier, finished auction is left as it is.
        // Rust parity: the `mbrn_allocated > 0` branch of
        // `execute_queue_auction` (see STEP 4).
        if (reservedCdt == 0) return 0;
        // [/STEP 2b]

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
        // WHY: the reservation is positive here (STEP 2b returned on 0).
        // Forward only when the Auction is wired. A deployment with no
        // Auction on the Disco freezes here with no sale behind it; the
        // deploy gate requires the wiring (`DeployFullSystem`
        // `_assertConformance`, "disco.auctionContract").
        // Rust parity: the corresponding `add_messages(start_mbrn_sale)`
        // call inside `execute_queue_auction` is gated by the
        // `mbrn_allocated > 0` branch.
        if (auctionContract != address(0)) {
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

        // [STEP 3: SLOT-ORDERED slash (Q83). The MBRN sold comes out of the
        //          HIGHEST occupied slot first; a slot is emptied before the
        //          next lower one is touched. Port of Rust `add_bad_debt`
        //          (execute.rs:1789-1807: "Slash from slot 1 (riskiest)
        //          first") applied at fill time, where the port slashes.
        //          WHY: the stakers who voted the highest LTV carry the
        //          first loss for it. A staker with a pending lower-LTV
        //          intent is still in the higher slot here (qnt:795-797).
        //          This REPLACES the pro-rata `deposit_loss_index` of
        //          BAD_DEBT_WATERFALL §2.2 — and with it the additive-index
        //          defect (board Q4): a slash is now an exact per-slot MBRN
        //          decrement, so Σ slot mbrn == assetTotalMbrn after every
        //          fill, for any number of auctions.
        //          Bounded: at most MAX_DISCO_SLOT iterations; the bitmap
        //          skips empty slots without a storage read.]
        _ltvCheckpoint(asset);
        {
            uint256 remaining = mbrnAmount;
            uint256 bm = slotBitmap[asset];
            for (uint256 sl = MembraneConstants.MAX_DISCO_SLOT; sl >= 1 && remaining != 0; --sl) {
                if (bm & (1 << sl) == 0) continue;
                SlotPool storage p = _slots[asset][sl];
                uint256 take = remaining < p.mbrn ? remaining : p.mbrn;
                remaining -= take;
                _setSlotMbrn(asset, sl, p, p.mbrn - take);
                // A slot slashed to nothing (or to a sub-1e-9 rate) is WIPED:
                // its vault tokens are void and the slot restarts at 1:1 for
                // the next depositor. Any sub-dust MBRN residue stays in the
                // slot and belongs to that next depositor.
                bool wiped = p.vt != 0 && (p.mbrn == 0 || p.mbrn * SLOT_RATE_FLOOR_INV < p.vt);
                if (wiped) {
                    _epochEndRevPerVt[asset][sl][p.epoch] = p.revPerVt;
                    assetTotalVT[asset] -= p.vt;
                    p.vt = 0;
                    p.epoch += 1;
                    p.lastRate = 0;
                } else if (p.vt != 0) {
                    // Re-baseline the rate hook: a slash is the one legal
                    // rate decrease (Rust has no hook on this path either).
                    p.lastRate = uint192(MembraneMath.mulRatio(p.mbrn, MembraneConstants.DECIMAL_FRACTIONAL, p.vt));
                }
                emit SlotSlashed(asset, sl, take, wiped);
            }
            // Unreachable while the freeze holds (snapshot bound, STEP 2):
            // the slots always hold at least the un-sold part of the snapshot.
            if (remaining != 0) revert MbrnUsedAboveAllocation(asset, mbrnAmount, mbrnAmount - remaining);
        }
        // [/STEP 3]

        // [STEP 4: external — settle MBRN payout to the buyer.
        //          WHY (CEI ordering): all state writes complete in STEPs
        //          2-3 before the single external call. The buyer is
        //          attacker-controlled (it is the Auction's `buyer` arg —
        //          whoever called `buySuppliedMBRN`); a reentry attempt
        //          into `submitDeposit` or any other public mutator is
        //          blocked by per-function `nonReentrant`. Audit
        //          M1-AUC-Mn-01 documents this as defensive but not
        //          structural.]
        mbrn.safeTransfer(buyer, mbrnAmount);
        emit MBRNSentForSale(asset, buyer, mbrnAmount, assetTotalMbrn[asset]);
        // [/STEP 4]

        // [STEP 5: the stake-weighted target fell (the top voters lost their
        //          weight) — drop the reading if the asset fell below the
        //          supply floor; otherwise it glides down from here.]
        _ltvReseat(asset);
        // [/STEP 5]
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

    /// @notice Q83 — the stake-weighted mean LTV the asset's stakers are
    ///         voting for RIGHT NOW: Σ(slot LTV × slot MBRN) / Σ(slot MBRN).
    ///         Port of Rust `query_average_ltvs` (query.rs:613-647).
    /// @dev    Returns 0 ("no reading") when the asset has no stake or its
    ///         stake is below the supply floor. This is the GOAL the reading
    ///         glides towards; nothing should gate solvency on it — consumers
    ///         read `queryAverageLTV`.
    ///         Supply floor (LTV-M-03 / LTVP-M-09): the effective floor is
    ///         `max(assetLtvSupplyFloor[asset], MIN_DISCO_LTV_SUPPLY)`. The
    ///         code constant is load-bearing because the per-asset setter is
    ///         `onlyOwner` and the owner renounces post-launch. Below the
    ///         floor Collateral falls back to `temp_ltv`.
    function targetAverageLTV(bytes32 asset) public view returns (uint256 ltv) {
        uint256 total = assetTotalMbrn[asset];
        if (total == 0) return 0;
        uint256 floorValue = assetLtvSupplyFloor[asset];
        if (floorValue < MembraneConstants.MIN_DISCO_LTV_SUPPLY) {
            floorValue = MembraneConstants.MIN_DISCO_LTV_SUPPLY;
        }
        if (total < floorValue) return 0;
        // Stake-weighted mean of the slot LTVs (floor).
        ltv = MembraneMath.mulRatio(ltvWeightedMbrn[asset], MembraneConstants.DISCO_SLOT_STEP, total);
        // Clamp into the asset's active band, then under the hard cap.
        AssetQueue storage q = assetQueues[asset];
        if (q.exists) {
            if (ltv > q.maxLTV) ltv = q.maxLTV;
            if (ltv < q.minLTV) ltv = q.minLTV;
        }
        if (ltv > MembraneConstants.MAX_LTV_HARD_CAP) ltv = MembraneConstants.MAX_LTV_HARD_CAP;
    }

    /// @notice Disco's LTV reading consumed by Collateral.currentMaxLTV.
    /// @dev    Returns 0 when the asset has no Disco reading; Collateral
    ///         treats 0 as "fall back to temp_ltv".
    ///         Q83: the reading is the stake-weighted slot average
    ///         (`targetAverageLTV`), RATE-LIMITED: from its last checkpoint it
    ///         moves towards the target by at most MAX_LTV_MOVE_PER_PERIOD
    ///         (5 pp) per LTV_GLIDE_PERIOD_S (14 d), in either direction.
    ///         Every action that changes the target checkpoints the reading
    ///         first, so the target is constant between checkpoints and this
    ///         view is exact with no poke. A stake placed, moved or removed in
    ///         this block therefore changes the reading by exactly 0 in this
    ///         block (no flash vote, up or down), and idle time banks nothing.
    function queryAverageLTV(bytes32 asset) external view returns (uint256) {
        LtvTrack memory t = _ltvTrack[asset];
        if (!t.seeded) return 0;
        uint256 target = targetAverageLTV(asset);
        // Below the floor without a reseat yet (the owner raised the floor):
        // no reading.
        if (target == 0) return 0;
        return _glide(t.applied, target, _ltvElapsed(t.checkpointAt));
    }

    /// @notice Q83 — the raw reading state (applied value, its timestamp,
    ///         whether a reading exists). For the lens and tests.
    ///         `checkpointAt` lies in the FUTURE while the asset is inside its
    ///         Collateral onboarding window: the reading is held at `applied`
    ///         until then.
    function ltvTrackOf(bytes32 asset) external view returns (uint256 applied, uint256 checkpointAt, bool seeded) {
        LtvTrack memory t = _ltvTrack[asset];
        return (t.applied, t.checkpointAt, t.seeded);
    }

    /// @dev Seconds of glide allowance earned since `checkpointAt`. The
    ///      checkpoint of an asset inside its Collateral onboarding window is
    ///      the END of that window (see `_ltvReseat`), so it can lie in the
    ///      future: until then the allowance is 0 and the reading is held.
    function _ltvElapsed(uint256 checkpointAt) private view returns (uint256) {
        return block.timestamp > checkpointAt ? block.timestamp - checkpointAt : 0;
    }

    /// @dev Q83 — what Collateral applies to `asset` right now, and until when
    ///      it ignores Disco (its onboarding window; 0 for a genesis asset).
    ///      `registered == false` when no Collateral is wired (unit fixtures:
    ///      the address has no code) or Collateral does not know the asset.
    ///      No try/catch: a wired Collateral that cannot answer for an asset
    ///      it has registered is a broken deployment and must fail loudly.
    function _collateralLtvLine(bytes32 asset) private view returns (bool registered, uint256 line, uint64 windowEnd) {
        address c = collateralContract;
        if (c.code.length == 0) return (false, 0, 0);
        bytes32 denom;
        (denom,,,,, windowEnd,) = ICollateralForDisco(c).assets(asset);
        if (denom == bytes32(0)) return (false, 0, 0);
        line = ICollateralForDisco(c).currentMaxLTV(asset);
        if (line > MembraneConstants.MAX_LTV_HARD_CAP) line = MembraneConstants.MAX_LTV_HARD_CAP;
        registered = true;
    }

    /// @dev Move `applied` towards `target` by at most the allowance that
    ///      `elapsed` seconds deliver. Never overshoots.
    function _glide(uint256 applied, uint256 target, uint256 elapsed) private pure returns (uint256) {
        if (applied == target) return applied;
        uint256 maxMove = MembraneMath.mulRatio(
            MembraneConstants.MAX_LTV_MOVE_PER_PERIOD, elapsed, MembraneConstants.LTV_GLIDE_PERIOD_S
        );
        if (target > applied) {
            return target - applied <= maxMove ? target : applied + maxMove;
        }
        return applied - target <= maxMove ? target : applied - maxMove;
    }

    /// @dev Q83: call BEFORE any change to slot MBRN, the supply floor or the
    ///      band. Advances the reading to "now" against the OLD target, so the
    ///      time already elapsed is spent on the old target and none of it is
    ///      banked for the new one.
    function _ltvCheckpoint(bytes32 asset) private {
        LtvTrack storage t = _ltvTrack[asset];
        if (!t.seeded) return;
        // Same block, or held until the end of the onboarding window: no
        // allowance has been earned, and the hold must not be shortened.
        if (block.timestamp <= t.checkpointAt) return;
        uint256 target = targetAverageLTV(asset);
        if (target != 0) {
            t.applied = uint128(_glide(t.applied, target, block.timestamp - t.checkpointAt));
        }
        t.checkpointAt = uint64(block.timestamp);
    }

    /// @dev Q83: call AFTER the change. Drops the reading when the asset fell
    ///      below the supply floor; seeds it when the asset first gets (or
    ///      regains) a reading.
    ///      SEED = what Collateral applies to the asset at this moment. The
    ///      reading is unseeded here, so `Collateral.currentMaxLTV` sees 0
    ///      from us and returns its own value (`temp_ltv`). Starting from that
    ///      value means the first stake cannot jump the asset's LTV — it
    ///      glides from where the asset already was.
    ///      HOLD: inside the asset's onboarding window Collateral ignores
    ///      Disco, so the glide does not run either — the checkpoint is set to
    ///      the window end. Otherwise the reading would bank up to 90 days of
    ///      allowance that borrowers never saw, and the asset's LTV would step
    ///      by that much in the block the window ends (defect R70).
    ///      With no Collateral wired (unit fixtures) or an asset Collateral
    ///      does not know, the seed is the target and there is no hold;
    ///      `_ltvPinToOnboarding` re-seats it if the asset is onboarded later.
    function _ltvReseat(bytes32 asset) private {
        LtvTrack storage t = _ltvTrack[asset];
        uint256 target = targetAverageLTV(asset);
        if (target == 0) {
            if (t.seeded) {
                t.seeded = false;
                emit LtvReadingSeeded(asset, 0, false);
            }
            return;
        }
        if (t.seeded) return;
        (bool registered, uint256 line, uint64 windowEnd) = _collateralLtvLine(asset);
        uint256 seed = registered ? line : target;
        t.applied = uint128(seed);
        t.checkpointAt = windowEnd > block.timestamp ? windowEnd : uint64(block.timestamp);
        t.seeded = true;
        emit LtvReadingSeeded(asset, seed, true);
    }

    /// @dev Q83: called by `_bootstrapAsset` right after `maybeOnboard`. If
    ///      stakers gave the asset a reading BEFORE Collateral knew it, that
    ///      reading was seeded at the target. Collateral now applies its
    ///      `temp_ltv` for 90 days; pin the reading to that line and hold it
    ///      until the window ends, exactly as `_ltvReseat` does for a stake
    ///      that arrives inside the window. No-op for an asset that is not in
    ///      a window (genesis asset: `maybeOnboard` was a no-op).
    function _ltvPinToOnboarding(bytes32 asset) private {
        LtvTrack storage t = _ltvTrack[asset];
        if (!t.seeded) return;
        (bool registered, uint256 line, uint64 windowEnd) = _collateralLtvLine(asset);
        if (!registered || windowEnd <= block.timestamp) return;
        t.applied = uint128(line);
        t.checkpointAt = windowEnd;
        emit LtvReadingSeeded(asset, line, true);
    }

    /// @notice Disco's per-asset comparative supply view consumed by §4
    ///         rate-induction code paths. Live (post-slash) MBRN under the
    ///         asset, per AUTONOMOUS_COLLATERAL.md §6.3.
    function comparativeSupply(bytes32 asset) external view returns (uint256) {
        return assetTotalMbrn[asset];
    }

    // -----------------------------------------------------------------
    // Views
    // -----------------------------------------------------------------

    /// @notice Per-user effective MBRN balance for `asset` (post-slash),
    ///         summed over the user's deposits at each deposit's slot rate.
    function userBalanceOf(address user, bytes32 asset) external view returns (uint256) {
        return _stakeOf(user, asset, false);
    }

    /// @notice Per-deposit effective MBRN balance (post-slash).
    function depositBalanceOf(bytes32 depositKey) external view returns (uint256) {
        return _depositMbrn(depositKey, false);
    }

    /// @notice Q83 — per-deposit effective MBRN balance NET of the VT reserved
    ///         by its active unstake requests: the stake that still votes.
    ///         Consumed by `DiscoCapVoting.committedWeight`.
    function depositVotingBalanceOf(bytes32 depositKey) external view returns (uint256) {
        return _depositMbrn(depositKey, true);
    }

    /// @notice Q83 — one slot pool of `asset`.
    function slotOf(bytes32 asset, uint256 slot)
        external
        view
        returns (uint256 mbrnAmount, uint256 vt, uint256 revPerVt, uint64 epoch)
    {
        SlotPool storage p = _slots[asset][slot];
        return (p.mbrn, p.vt, p.revPerVt, p.epoch);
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

    // -----------------------------------------------------------------
    // Internal helpers
    // -----------------------------------------------------------------

    /// @dev Q83: revert unless a deposit or a move may ENTER `slot` of
    ///      `asset`. Rust `validate_slot_ltv` (execute.rs:55-63). A queue, if
    ///      one exists, must be active and the slot inside its band; with no
    ///      queue every slot 1..MAX_DISCO_SLOT is enterable.
    function _requireEnterableSlot(bytes32 asset, uint256 slot) internal view {
        if (slot == 0 || slot > MembraneConstants.MAX_DISCO_SLOT) revert InvalidSlot(asset, slot);
        AssetQueue storage q = assetQueues[asset];
        if (q.exists) {
            // (`exists=false` keeps the "no queue" model for assets onboarded
            // after the owner renounced — `createQueue` is owner-only.)
            if (!q.active) revert AssetQueueInactive(asset);
            uint256 ltv = slot * MembraneConstants.DISCO_SLOT_STEP;
            if (ltv < q.minLTV || ltv > q.maxLTV) revert InvalidSlot(asset, slot);
        }
    }

    /// @dev Q83: the slot at the asset's current stake-weighted LTV (rounded
    ///      down), clamped into the enterable band; the lowest enterable slot
    ///      when the asset has no stake. Used for the acquisition path, which
    ///      carries no LTV opinion.
    function _neutralSlot(bytes32 asset) internal view returns (uint256 slot) {
        uint256 total = assetTotalMbrn[asset];
        slot = total == 0 ? 1 : ltvWeightedMbrn[asset] / total;
        if (slot == 0) slot = 1;
        AssetQueue storage q = assetQueues[asset];
        if (q.exists) {
            uint256 lo = (q.minLTV + MembraneConstants.DISCO_SLOT_STEP - 1) / MembraneConstants.DISCO_SLOT_STEP;
            uint256 hi = q.maxLTV / MembraneConstants.DISCO_SLOT_STEP;
            if (slot < lo) slot = lo;
            if (slot > hi) slot = hi;
        }
    }

    /// @dev Q83: the ONLY writer of a slot's `mbrn`. Keeps the asset total,
    ///      the LTV numerator and the occupancy bitmap in step.
    function _setSlotMbrn(bytes32 asset, uint256 slot, SlotPool storage p, uint256 newMbrn) private {
        uint256 old = p.mbrn;
        if (newMbrn == old) return;
        p.mbrn = newMbrn;
        if (newMbrn > old) {
            uint256 d = newMbrn - old;
            assetTotalMbrn[asset] += d;
            ltvWeightedMbrn[asset] += d * slot;
            if (old == 0) slotBitmap[asset] |= (1 << slot);
        } else {
            uint256 d = old - newMbrn;
            assetTotalMbrn[asset] -= d;
            ltvWeightedMbrn[asset] -= d * slot;
            if (newMbrn == 0) slotBitmap[asset] &= ~(uint256(1) << slot);
        }
        comparativeSupplyOf[asset] = assetTotalMbrn[asset];
    }

    /// @dev Vault tokens for `amount` MBRN at the slot's rate (floor). An
    ///      empty pool mints 1:1 (Rust `calculate_vault_tokens`).
    function _toVt(SlotPool storage p, uint256 amount) private view returns (uint256) {
        if (p.vt == 0) return amount;
        return MembraneMath.mulRatio(amount, p.vt, p.mbrn);
    }

    /// @dev MBRN for `vt` vault tokens at the slot's rate (floor). Rust
    ///      `calculate_base_tokens`.
    function _toMbrn(SlotPool storage p, uint256 vt) private view returns (uint256) {
        if (p.vt == 0) return 0;
        return MembraneMath.mulRatio(vt, p.mbrn, p.vt);
    }

    /// @dev Effective MBRN of one deposit; 0 if its slot epoch was wiped.
    function _depositMbrn(bytes32 key, bool netPending) private view returns (uint256) {
        BackingDeposit storage d = backingDeposits[key];
        if (!d.exists) return 0;
        DepositSlot memory ds = depositSlotOf[key];
        SlotPool storage p = _slots[assetOfDeposit[key]][ds.slot];
        if (p.epoch != ds.epoch) return 0;
        uint256 vt = d.vaultTokens;
        if (netPending) vt = _sat(vt, depositPendingVt[key]);
        return _toMbrn(p, vt);
    }

    /// @dev Effective MBRN of `user` under `asset`: Σ over the user's deposits
    ///      at each deposit's slot rate. `netPending` excludes VT reserved by
    ///      active unstake requests (the voting stake). Bounded by
    ///      MAX_USER_DEPOSITS_PER_ASSET.
    /// @notice Q83: replaces the cached `_userVtTotal` aggregate — vault
    ///         tokens of different slots have different rates after a slash,
    ///         so a raw VT sum is not a stake measure (and VT minted in a
    ///         heavily slashed slot would be cheap vote weight).
    function _stakeOf(address user, bytes32 asset, bool netPending) internal view returns (uint256 sum) {
        bytes32[] storage keys = _userDepositKeys[user][asset];
        uint256 len = keys.length;
        for (uint256 i = 0; i < len; ++i) {
            sum += _depositMbrn(keys[i], netPending);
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

    function _removeDeposit(bytes32 asset, bytes32 depositKey) internal {
        BackingDeposit storage d = backingDeposits[depositKey];
        address user = d.user;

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

        delete backingDeposits[depositKey];
        delete assetOfDeposit[depositKey];
        delete depositSlotOf[depositKey];
        delete _depositRevSnap[depositKey];
        delete depositPendingVt[depositKey];
        emit DepositRemoved(depositKey, asset, user);
    }

    /// @notice Rate-assurance hook (port style rule #4), per SLOT — Rust
    ///         `update_rate_assurance` / `execute_rate_assurance`
    ///         (execute.rs:1936-1988) is keyed (asset, slot) too.
    /// @dev    Asserts that the slot's MBRN-per-VT rate did not fall across a
    ///         deposit, an unstake or a move (each floors in the pool's
    ///         favour). The one legal decrease — a bad-debt slash — writes
    ///         the new baseline itself in `sendMBRNForSale`. No upper bound
    ///         (Pass-B-C-3): the rate is an exchange ratio, not an interest
    ///         rate, and legitimately grows with `addDepositTokenRevenue`.
    function _assertSlotRate(bytes32 asset, SlotPool storage p) private {
        if (p.vt == 0) {
            // No VT supply ⇒ rate undefined. Reset baseline.
            p.lastRate = 0;
            return;
        }
        // Saturating: a rate above 2^192 cannot occur (MBRN supply × 1e18 /
        // 1 wei of VT is ~1e63 at most only in theory), and a saturated
        // baseline only makes the hook stricter.
        uint256 rate = MembraneMath.mulRatio(p.mbrn, MembraneConstants.DECIMAL_FRACTIONAL, p.vt);
        if (rate > type(uint192).max) rate = type(uint192).max;
        if (rate < p.lastRate) revert VtRateDecreased(asset, p.lastRate, rate);
        p.lastRate = uint192(rate);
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

    /// @notice UpdateDeposit — change `revenueDestination` or `user` (deposit
    ///         owner) on a live deposit.
    /// @dev    LTVP-M-03 fix. Ports Rust `update_deposit`
    ///         (execute.rs:1161-1244). Auth: deposit owner only. The manager
    ///         rotation path is DELETED (§6 RULED 2026-08-23).
    function updateDeposit(
        bytes32 depositKey,
        address newOwner,
        address newRevenueDest,
        bool clearRevenueDest
    ) external nonReentrant {
        // [STEP 1: load + auth]
        BackingDeposit storage d = backingDeposits[depositKey];
        if (!d.exists) revert DepositMissing(depositKey);
        if (msg.sender != d.user) revert NotOwnerOrManager();
        bytes32 asset = _assetForDeposit(depositKey, d);
        // [/STEP 1]

        // Capture old values for the event.
        address oldOwner = d.user;
        address oldRevenueDest = d.revenueDestination;

        // [STEP 2: ownership change — owner-only]
        if (newOwner != address(0)) {
            // Move the deposit key in the (user, asset) index. Rebuild
            // presence flags atomically.
            if (newOwner != oldOwner) {
                // Q83: an unstake request pays its creator and reserves VT
                // on the deposit — hand-over with one pending would split
                // the stake between two owners.
                if (depositPendingVt[depositKey] != 0) revert DepositHasPendingUnstake(depositKey);
                // Q83: revenue is settled per deposit, so pay the OLD owner
                // what the deposit earned up to now before it changes hands.
                _claimRevenueInternal(oldOwner, asset);
                if (_userDepositKeys[newOwner][asset].length >= MAX_USER_DEPOSITS_PER_ASSET) {
                    revert DepositLimitReached(newOwner, asset, MAX_USER_DEPOSITS_PER_ASSET);
                }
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
                d.user = newOwner;
                // The stake left the old owner: their route votes must not
                // exceed what they still hold.
                if (_voterTotalWeight(asset, oldOwner) > _voterStake(asset, oldOwner)) {
                    _clearVoterVotes(asset, oldOwner);
                    _recomputeActiveSet(asset);
                }
                // R136: the stake stops counting for the old owner's cap
                // proposal now. It counts for the new owner's, if it has one.
                _capVoteSync(asset, depositKey, newOwner);
            }
        }
        // [/STEP 2]

        // [STEP 3: revenue destination — owner-only]
        if (newRevenueDest != address(0) || clearRevenueDest) {
            d.revenueDestination = clearRevenueDest ? address(0) : newRevenueDest;
        }
        // [/STEP 3]

        emit DepositUpdated(
            depositKey,
            oldOwner,
            d.user,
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
    /// to the protocol — when the user relabels themselves as their own
    /// affiliate, `claimRevenueForUser` STEP 2 diverts `config.affiliateFee ×
    /// claimed` back to them as the affiliate sink — *on top of* the residual
    /// user payout in STEP 3.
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
                // R77: keep the list in time order. The split pays affiliate
                // i up to the time of affiliate i + 1, so a swap-and-pop
                // would put the newest row in the middle.
                for (uint256 k = i; k + 1 < len; ++k) {
                    list[k] = list[k + 1];
                }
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


    /// @notice PruneExpiredUnstakes — permissionless GC of unstake rows
    ///         whose `expireTime < now`. Quint qnt:498-531 / LTVP-Mn-11.
    /// @dev    Bounded iteration via the `keys` array. Callers can chunk if
    ///         the unbounded list grows large.
    ///         R138: a pruned request gives back its reservation, exactly as
    ///         the owner's `cancelUnstake` does (`_releaseUnstakeRequest`):
    ///         the stake votes again, on routes and on the supply cap, and
    ///         the deposit can move and change owner again. Owner ruling
    ///         2026-09-10: a missed window leaves the stake bonded. No MBRN
    ///         moves. The preconditions are the request being active and
    ///         past its window; anyone may call.
    function pruneExpiredUnstakes(bytes32[] calldata keys) external nonReentrant returns (uint256 pruned) {
        for (uint256 i = 0; i < keys.length; ++i) {
            UnstakeRequest storage r = unstakeRequests[keys[i]];
            if (!r.active) continue;
            if (block.timestamp <= r.expireTime) continue;
            _releaseUnstakeRequest(keys[i], r);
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

    /// @notice STEP BA-7 default LiqQueue band for an autonomously-onboarded
    ///         asset. Matches `DeployFullSystem.s.sol` LQ_MAX_PREMIUM (30) /
    ///         LQ_BID_THRESHOLD (1e24) — the launch-configured defaults every
    ///         genesis collateral is wired with.
    uint256 public constant LQ_DEFAULT_MAX_PREMIUM = 39; // Q68 grid: slot 39 = 30 %
    uint256 public constant LQ_DEFAULT_BID_THRESHOLD = 1e24;

    /// @notice Minimum `observationCardinality` a pool must carry to enter the
    ///         active set — a non-forgeable lower bound on distinct-block
    ///         observation history (specs/ORACLE_ROUTE_HEALTH.md §5). Cardinality
    ///         advances ≤ once per block on writes, so it cannot be
    ///         fast-forwarded; this is the "pool isn't freshly spun up" proof
    ///         that `observe(largeSecondsAgo)` structurally cannot give for
    ///         active pools. ~3600 ≈ ≥ a half-day of distinct active blocks at
    ///         ~12s/block (and bounded above by the V3 max of 65_535).
    uint16 public constant MIN_OBS_CARDINALITY = 3600;

    /// @notice Per-asset registry of proposed routes. APPEND-ONLY: a route's
    ///         index is its id for ever and is never reused, so a vote sent
    ///         for an index can never land on a different route.
    mapping(bytes32 => V3PoolSelector.Route[]) internal _routes;

    /// @notice R60 — the most routes of one asset that can be LIVE (votable
    ///         and eligible for the active set) at one time.
    /// @dev    Every stake change of a voter — deposit, unstake request,
    ///         unstake, restake, deposit hand-over — reads that voter's votes
    ///         on each route and may re-rank the active set. Those loops ran
    ///         over EVERY route ever proposed, and a proposal is free, so
    ///         6,865 proposals put `requestUnstake` over the per-transaction
    ///         gas cap and locked the asset's Disco stake in (board R60, run
    ///         2026-11-13). Owner, 2026-11-15: "make it O(1) or cap it".
    ///         The loops now run over the live routes only, at most this
    ///         many, whatever was ever proposed. The active set is still the
    ///         top 5 by votes, so 16 leaves 11 challengers.
    ///         WHO CAN PROPOSE is unchanged while there is room. When the
    ///         set is full, a route enters only with MORE votes than the
    ///         weakest live route has (`proposeRouteAndVote`), and takes its
    ///         place. So a place cannot be held without stake votes, and a
    ///         staker with more weight than the weakest route always gets a
    ///         route in.
    uint256 public constant MAX_LIVE_ROUTES = 16;

    /// @dev asset ⇒ ids (indices into `_routes[asset]`) of the live routes.
    mapping(bytes32 => uint256[]) internal _liveRoutes;
    /// @dev asset ⇒ route id ⇒ position in `_liveRoutes[asset]` plus one.
    mapping(bytes32 => mapping(uint256 => uint256)) internal _livePos;

    /// @notice Per-(asset, routeIdx, voter) → vote weight.
    mapping(bytes32 => mapping(uint256 => mapping(address => uint256))) public votes;

    /// @notice Per-(asset, routeIdx) → total vote weight.
    mapping(bytes32 => mapping(uint256 => uint256)) public totalVotesByRoute;

    /// @notice Per-asset → current active top-5 route indices.
    /// @dev R60/R43: `uint32`, was `uint8`. Route ids are never reused, so
    ///      they pass 255 on an asset with many proposals, and a `uint8`
    ///      silently named a different route (R43).
    mapping(bytes32 => uint32[5]) internal _activeRouteIndices;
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
    /// @notice R60 — a live route lost its place to `byRouteIdx`.
    event RouteEvicted(bytes32 indexed asset, uint256 routeIdx, uint256 byRouteIdx);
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
    /// @notice R60 — `MAX_LIVE_ROUTES` routes are live. Use
    ///         `proposeRouteAndVote` with more votes than the weakest has.
    error RouteSetFull(bytes32 asset);
    /// @notice R60 — the route was evicted (or never entered the live set).
    error RouteNotLive(bytes32 asset, uint256 idx);
    /// @notice R60 — a new route must bring MORE votes than the weakest live
    ///         route has to take its place.
    error RouteVotesNotAboveWeakest(uint256 offered, uint256 weakest);
    /// @notice §8 propose-time pre-check: route is non-canonical or lacks the
    ///         minimum observation history. Only raised when the route-health
    ///         gate is enabled.
    error RouteUnhealthyAtPropose(bytes32 asset);
    error VoteWeightExceedsStake(uint256 attempted, uint256 stake);
    error VoteUnderflow(uint256 attempted, uint256 current);
    error FeeOnTransferAsset(bytes32 asset);
    error NoBootstrapInfrastructure();
    /// @notice R4 — a production bootstrap (oracle wired) had no selectable
    ///         price route, or the `setRouteOracle` push reverted. The whole
    ///         onboard aborts atomically; the asset retries via the
    ///         permissionless entry once a route exists.
    error BootstrapOracleRouteFailed(bytes32 asset);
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
    ///         R60: reverts `RouteSetFull` when `MAX_LIVE_ROUTES` routes are
    ///         live. A staker then uses `proposeRouteAndVote`.
    function proposeRoute(bytes32 asset, V3PoolSelector.Route calldata route)
        external
        nonReentrant
        returns (uint256 routeIdx)
    {
        _requireProposable(asset, route);
        if (_liveRoutes[asset].length >= MAX_LIVE_ROUTES) revert RouteSetFull(asset);
        routeIdx = _pushLiveRoute(asset, route);
        emit RouteProposed(asset, routeIdx);
    }

    /// @notice R60 — propose a route and vote `weight` on it in one call. If
    ///         the live set is full, the route takes the place of the WEAKEST
    ///         live route (fewest votes; among equals, the newest), and
    ///         `weight` must be strictly more than that route's votes.
    /// @dev    The votes are real: `weight` counts against the caller's stake
    ///         like any `voteRoute`. An evicted route keeps its index, cannot
    ///         be voted and is not read by any loop. Its voters' weight is
    ///         free again at once (their totals are summed over live routes).
    ///         The same route can be proposed again, as a new index.
    function proposeRouteAndVote(bytes32 asset, V3PoolSelector.Route calldata route, uint256 weight)
        external
        nonReentrant
        returns (uint256 routeIdx)
    {
        _requireProposable(asset, route);
        if (weight == 0) revert ZeroAmount();
        uint256[] storage live = _liveRoutes[asset];
        uint256 n = live.length;
        uint256 evicted = type(uint256).max;
        if (n >= MAX_LIVE_ROUTES) {
            // The weakest live route. Bounded by MAX_LIVE_ROUTES.
            uint256 weakest = type(uint256).max;
            for (uint256 k = 0; k < n; ++k) {
                uint256 id = live[k];
                uint256 t = totalVotesByRoute[asset][id];
                if (t < weakest || (t == weakest && id > evicted)) {
                    weakest = t;
                    evicted = id;
                }
            }
            if (weight <= weakest) revert RouteVotesNotAboveWeakest(weight, weakest);
            _dropLiveRoute(asset, evicted);
        }
        routeIdx = _pushLiveRoute(asset, route);
        emit RouteProposed(asset, routeIdx);
        if (evicted != type(uint256).max) emit RouteEvicted(asset, evicted, routeIdx);
        _voteRoute(asset, routeIdx, weight);
    }

    function _requireProposable(bytes32 asset, V3PoolSelector.Route calldata route) internal view {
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
    }

    /// @dev Append a route and make it live. The id is the array index.
    function _pushLiveRoute(bytes32 asset, V3PoolSelector.Route memory route) internal returns (uint256 routeIdx) {
        _routes[asset].push(route);
        routeIdx = _routes[asset].length - 1;
        if (routeIdx > type(uint32).max) revert RouteIndexOutOfRange(routeIdx);
        _liveRoutes[asset].push(routeIdx);
        _livePos[asset][routeIdx] = _liveRoutes[asset].length;
    }

    /// @dev Take a route out of the live set (swap-and-pop).
    function _dropLiveRoute(bytes32 asset, uint256 routeIdx) internal {
        uint256[] storage live = _liveRoutes[asset];
        uint256 pos = _livePos[asset][routeIdx] - 1;
        uint256 last = live.length - 1;
        if (pos != last) {
            uint256 moved = live[last];
            live[pos] = moved;
            _livePos[asset][moved] = pos + 1;
        }
        live.pop();
        delete _livePos[asset][routeIdx];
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
        if (_livePos[asset][routeIdx] == 0) revert RouteNotLive(asset, routeIdx);
        if (weight == 0) revert ZeroAmount();
        _voteRoute(asset, routeIdx, weight);
    }

    function _voteRoute(bytes32 asset, uint256 routeIdx, uint256 weight) internal {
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
        if (_livePos[asset][routeIdx] == 0) revert RouteNotLive(asset, routeIdx);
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
        uint256[] storage live = _liveRoutes[asset];
        uint256 n = live.length; // R60: live routes only, at most MAX_LIVE_ROUTES
        for (uint256 k = 0; k < n; k++) {
            uint256 i = live[k];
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
        // M6: exclude VT reserved by an active unstake request — that stake is
        // on its way out and must not confer voting power. Q83: summed per
        // deposit at each deposit's slot rate.
        return _stakeOf(voter, asset, true);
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
        uint256[] storage live = _liveRoutes[asset];
        uint256 n = live.length; // R60: live routes only, at most MAX_LIVE_ROUTES
        bool changed;
        for (uint256 k = 0; k < n; ++k) {
            uint256 i = live[k];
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
        uint256[] storage live = _liveRoutes[asset];
        uint256 n = live.length; // R60: live routes only, at most MAX_LIVE_ROUTES
        for (uint256 k = 0; k < n; k++) {
            tot += votes[asset][live[k]][voter];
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
        uint256[] storage live = _liveRoutes[asset];
        uint256 n = live.length; // R60: at most MAX_LIVE_ROUTES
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
        // WHY: O(N*5) over the LIVE routes, N <= MAX_LIVE_ROUTES (R60). The
        // order is votes descending, then route id ascending — the order the
        // scan over every index gave before. The live list is not kept in id
        // order (an eviction swaps), so the id is compared explicitly.
        uint32[5] memory top;
        uint8 picked = 0;
        bool[] memory used = new bool[](n);

        uint256 K = n < 5 ? n : 5;
        for (uint256 k = 0; k < K; k++) {
            uint256 bestPos = type(uint256).max;
            uint256 bestId = 0;
            uint256 bestScore = 0;
            for (uint256 j = 0; j < n; j++) {
                if (used[j]) continue;
                uint256 id = live[j];
                uint256 score = totalVotesByRoute[asset][id];
                if (bestPos == type(uint256).max || score > bestScore || (score == bestScore && id < bestId)) {
                    bestPos = j;
                    bestId = id;
                    bestScore = score;
                }
            }
            if (bestPos == type(uint256).max) break;
            used[bestPos] = true;
            top[picked++] = uint32(bestId);
        }
        // [/STEP RA-1]

        // [STEP RA-2: optionally filter the vote-ranked top-5 through the
        // route-health gate (§4 liquidity floor + §5 maturity/authenticity/
        // history), then set the active set + push it to the Oracle. When the
        // gate is disabled `finalTop == top` and behavior is unchanged.
        // NOTE: filtering is applied to the picked top-5 only — an unhealthy
        // route in a top-5 slot is dropped but a healthy route ranked #6 is
        // NOT promoted (bounded gas; documented in §13).]
        uint32[5] memory finalTop;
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
            uint32 routeIdx = _activeRouteIndices[asset][i];
            active[i] = _routes[asset][routeIdx];
        }
        _pushActiveRoutesToOracle(asset, active, count);
    }

    function activeRouteCountFor(bytes32 asset) external view returns (uint8) {
        return _activeRouteCount[asset];
    }

    /// @dev R60/R43: returns `uint32` (was `uint8`). Route ids pass 255.
    function activeRouteIndexAt(bytes32 asset, uint8 i) external view returns (uint32) {
        return _activeRouteIndices[asset][i];
    }

    /// @notice Every route ever proposed for `asset` (ids `0 .. count - 1`).
    function routeCountFor(bytes32 asset) external view returns (uint256) {
        return _routes[asset].length;
    }

    /// @notice R60 — how many routes are live (votable). At most `MAX_LIVE_ROUTES`.
    function liveRouteCountFor(bytes32 asset) external view returns (uint256) {
        return _liveRoutes[asset].length;
    }

    /// @notice R60 — the route id at position `i` of the live set (no order).
    function liveRouteAt(bytes32 asset, uint256 i) external view returns (uint256) {
        return _liveRoutes[asset][i];
    }

    /// @notice R60 — whether route `idx` is live.
    function isRouteLive(bytes32 asset, uint256 idx) external view returns (bool) {
        return _livePos[asset][idx] != 0;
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
            // Q83: a reading that stakers set before this registration is
            // pinned to the onboarding line until the window ends.
            _ltvPinToOnboarding(asset);
        }
        // [/STEP BA-5]

        // [STEP BA-6: seed the route registry + push to Oracle.]
        if (pickedRoute.length > 0) {
            _pushLiveRoute(asset, pickedRoute); // id 0, live
            _activeRouteIndices[asset][0] = 0;
            _activeRouteCount[asset] = 1;
            // §14.2: seed the asset's allowed-quote set with the bootstrap
            // route's terminal quote (the genesis pricing denomination).
            _seedAllowedQuote(asset, V3PoolSelector.routeTerminalQuote(pickedRoute));
        }
        // R4 (atomic oracle push): a PRODUCTION bootstrap — one where route
        // ENUMERATION is active (`v3Factory != 0`) and an oracle is wired — MUST
        // land a price route atomically; NO swallow-all. If enumeration found no
        // selectable route, OR the push reverts, the whole onboard aborts
        // (`BootstrapOracleRouteFailed`) and the asset retries via the
        // permissionless entry once a pool exists. When `v3Factory == 0` routes
        // are supplied out-of-band by route VOTING (`_syncRouteToOracle`, the
        // graceful `oracleSyncDiverged` path), so a route-less bootstrap is the
        // normal two-phase onboard — permissive. `oracleContract == 0` (pure
        // harness, e.g. the ACW fixture) is likewise permissive.
        if (oracleContract != address(0) && v3Factory != address(0)) {
            if (pickedRoute.length == 0) revert BootstrapOracleRouteFailed(asset);
            V3PoolSelector.Route[] memory pushed = new V3PoolSelector.Route[](1);
            pushed[0] = pickedRoute;
            try IOracleForDisco(oracleContract).setRouteOracle(asset, pushed, ROUTE_TWAP_SECS) {}
            catch {
                revert BootstrapOracleRouteFailed(asset);
            }
        }
        // [/STEP BA-6]

        // [STEP BA-7: autonomous cross-organ self-wire (create-once, AAW-R3).]
        // WHY: for an autonomous asset the denom IS the token address (the trust
        // anchor), so `denom == bytes32(uint160(token))` round-trips. Legacy
        // bytes32-label denoms (genesis WETH/…) DON'T round-trip and skip this —
        // they are launch-wired by the owner. Each leg is gated on its wired
        // address; NO try/catch — any organ revert (e.g. a create-once collision
        // with a launch-wired denom) aborts the whole bootstrap.
        address token = tokenAddr;
        if (bytes32(uint256(uint160(token))) == asset) {
            if (cdpContract != address(0)) {
                ICdpSelfWire(cdpContract).setAssetToken(asset, token);
            }
            if (liqQueueContract != address(0)) {
                ILiqQueueSelfWire(liqQueueContract).addQueue(
                    asset, LQ_DEFAULT_MAX_PREMIUM, LQ_DEFAULT_BID_THRESHOLD, IERC20(token)
                );
            }
            if (liquidationEngineContract != address(0)) {
                IEngineSelfWire(liquidationEngineContract).setCollateralToken(asset, IERC20(token));
            }
        }
        // [/STEP BA-7]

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

    // -----------------------------------------------------------------
    // R136 — the supply-cap vote hook
    // -----------------------------------------------------------------

    /// @notice R136 — the supply-cap vote contract (`DiscoCapVoting`). It
    ///         keeps running sums of the voting stake. LtvDisco calls it on
    ///         every path that changes a deposit's voting stake, its slot or
    ///         its owner. Zero ⇒ no call.
    address public capVoteHook;

    /// @dev R139: counts every `requestUnstake`. It is part of the request
    ///      key, so no two requests share a key (and a row), whatever the
    ///      deposit, the caller and the block. Declared last, so no earlier
    ///      storage slot moves.
    uint256 private _unstakeRequestNonce;

    /// @notice R136 — gas the hook must have been given before its failure is
    ///         accepted. See `_capVoteSync`. Not a cap on the hook: the call
    ///         forwards all gas.
    uint256 internal constant CAP_VOTE_HOOK_MIN_GAS = 300_000;

    error CapVoteHookAlreadySet();
    error CapVoteHookNotAContract();
    /// @notice R136 — the hook failed and the caller gave too little gas to
    ///         tell a real failure from a starved call. Send more gas.
    error CapVoteHookStarved();

    event CapVoteHookSet(address indexed hook);
    /// @notice R136 — the hook reverted. The deposit change went through. The
    ///         vote's record of this deposit is stale until anyone calls
    ///         `DiscoCapVoting.sync(asset, [key])`.
    event CapVoteHookFailed(bytes32 indexed asset, bytes32 indexed key);

    /// @notice R136 — wire the supply-cap vote. Owner-only and SET-ONCE, so it
    ///         is fixed at the launch renounce. PORT-ONLY (N4).
    function setCapVoteHook(address hook) external onlyOwner {
        if (hook.code.length == 0) revert CapVoteHookNotAContract();
        if (capVoteHook != address(0)) revert CapVoteHookAlreadySet();
        capVoteHook = hook;
        emit CapVoteHookSet(hook);
    }

    /// @dev R136 — tell the cap vote that deposit `key` changed. `owner` is
    ///      the deposit's owner AFTER the change (zero when it was removed).
    ///      Call it after every state write of the change: the hook reads the
    ///      deposit back through the public getters.
    ///
    ///      The hook must not be able to block an exit (owner rule
    ///      2026-11-17: a hostile hook cannot brick a transaction, and a
    ///      fallback is better than a hard gas cap). So the call sits in a
    ///      `try`, with no gas limit. A revert in the hook is logged and the
    ///      exit goes on. The vote's record of that one deposit is then stale
    ///      until anyone calls `DiscoCapVoting.sync`.
    ///
    ///      One failure is NOT accepted: the caller starving the hook. A call
    ///      gets at most 63/64 of the gas left (EIP-150). A caller could pick
    ///      a gas limit that lets the hook run out and still finish the exit
    ///      on the last 1/64, and so keep its stake counted after it left. If
    ///      the hook failed and less than 1/63 of CAP_VOTE_HOOK_MIN_GAS is
    ///      left, the hook had less than CAP_VOTE_HOOK_MIN_GAS: revert, and
    ///      the caller sends more gas. A hook that fails with that much gas
    ///      is a broken hook, and it does not block.
    function _capVoteSync(bytes32 asset, bytes32 key, address owner) private {
        address hook = capVoteHook;
        // LOAD-BEARING: a high-level call to an address with no code reverts
        // outside the `try`. Zero has no code, so this is also the unset case.
        if (hook.code.length == 0) return;
        try IDiscoCapVoteHook(hook).onDepositChange(asset, key, owner) {}
        catch {
            if (gasleft() < CAP_VOTE_HOOK_MIN_GAS / 63) revert CapVoteHookStarved();
            emit CapVoteHookFailed(asset, key);
        }
    }
}
