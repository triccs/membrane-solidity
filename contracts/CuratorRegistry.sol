// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import {MembraneAccessControl} from "./lib/AccessControl.sol";
import {MembraneConstants} from "./lib/Constants.sol";
import {MembraneMath} from "./lib/Math.sol";
import {ICuratorRegistry} from "./interfaces/ICuratorRegistry.sol";
import {IAvoidanceRateSource} from "./interfaces/IAvoidanceRateSource.sol";
import {CuratorRegistryInvariants} from "./invariants/CuratorRegistryInvariants.sol";

// =====================================================================
// Local cross-organ interfaces (adapted to the existing getters)
// =====================================================================

/// @title  IFactoryView
/// @notice Minimal read of the DeploymentVaultFactory's instance registry.
/// @dev    The `DeploymentVaultFactory` exposes recognition via the public
///         mapping `isFactoryVault(address) => bool` (the same getter
///         `UniswapV3SellWallRouter.onlyCdp` consumes). `list()` gates on it
///         so only factory-minted proxies (audited implementation + funded
///         conformance probe) can be listed.
interface IFactoryView {
    function isFactoryVault(address vault) external view returns (bool);
}

/// @title  IRevDistRevenueRouter
/// @notice The RevenueDistributor bookkeeping entrypoint used to route slashed
///         bond CDT. The registry `safeTransfer`s the slashed CDT to the
///         distributor and then calls `recordRevenue` so the distributor
///         attributes it to the canonical CDT key.
/// @dev    DEPLOY WIRING REQUIRE: the RevenueDistributor gates `recordRevenue`
///         on a per-address allowlist (R-1). The deploy script MUST call
///         `RevenueDistributor.setRevenueSource(address(this registry), true)`
///         or every `slash` will revert `NotAuthorized`.
interface IRevDistRevenueRouter {
    function recordRevenue(bytes32 asset, uint256 amount) external;
}

/// @title  IVaultAsset
/// @notice Minimal read of a listed vault's ERC-4626 deposit asset, used ONLY
///         to classify redemption exposure at `list()` (HP-35 / HP-35b): a
///         vault whose `asset()` equals the CDT is CDT-denominated and faces no
///         redemption discipline, so it is EXCLUDED from setting the avoidance
///         rate. The probe is defensive — an address with no `asset()` signal
///         (e.g. a non-4626 address) defaults to redemption-EXPOSED (included),
///         which is safe because production listings are factory-gated to real
///         CuratorVault (ERC-4626) instances that always answer `asset()`.
interface IVaultAsset {
    function asset() external view returns (address);
}

/// @title  CuratorRegistry
/// @notice Curator-layer M1 (docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md): listing,
///         bonds + AUM caps, the realized-payment ranking ledger with 0.5%
///         buckets, and bond slashing. PORT-ONLY — no Rust analogue.
///
///         Design anchors (stable IDs; economics fixed by the memo — not
///         re-derived here):
///         - HP-7/37c:  bond scales capacity. Bond-free base cap = 100_000e18
///           CDT-value; above it, `aumCap = BASE_CAP + bonded × 1e18 /
///           bondCurve(ramp)`, where `bondCurve` decays LINEARLY 20% → 5% over
///           90 days of clean record. Any slash resets the ramp clock.
///         - HP-5:  ranking = trailing REALIZED payments ÷ AUM (annualized WAD,
///           size-neutral). Declared-% changes gated 7 days.
///         - HP-8:  slash = min(failedAmount, 10% of bond) per incident; the
///           CDT routes through the RevenueDistributor, never to the lender.
///         - HP-25: ranking is bucketed into 0.5%-point payment-rate buckets
///           (code constant), ascending from the lowest-paying bucket.
///         - HP-27: bond exit = declared-cap winddown + a 7-day delay; the
///           bond is only releasable once the vault's reported AUM sits at or
///           below the declared cap.
///
///         ADMIN SURFACE (specs/CAPITAL_LOSS_SURFACE.md HP-A1..A3): the slash
///         cap (10% of bond) and every bond-curve parameter (base cap, curve
///         start/floor, ramp length) are CODE CONSTANTS with NO setters in
///         this first cut — there is no admin lever to strand or free-ride a
///         curator's bond.
/// @dev    Runtime invariants (bond conservation, ramp/curve/cap bounds) are
///         checked from `_checkInvariants` + targeted per-vault asserts on the
///         money paths, in the house style.
contract CuratorRegistry is
    ICuratorRegistry,
    IAvoidanceRateSource,
    MembraneAccessControl,
    ReentrancyGuard
{
    using SafeERC20 for IERC20;

    // -----------------------------------------------------------------
    // Constants (all pinned by docs/…-HONEYPOT-DESIGN.md §A11; code-level
    // per specs/CAPITAL_LOSS_SURFACE.md HP-A1/A2 — no setters)
    // -----------------------------------------------------------------

    /// @notice Bond-free base AUM cap (CDT-value, 1e18). HP-37c / §A11.
    uint256 public constant BASE_CAP = 100_000e18;

    /// @notice Bond-curve start: required bond = 20% of incremental cap at a
    ///         fresh (ramp 0) reputation clock. HP-37c / §A11.
    uint256 public constant BOND_CURVE_START_WAD = 20e16; // 0.20e18

    /// @notice Bond-curve floor: 5% of incremental cap at a fully-ramped clock.
    uint256 public constant BOND_CURVE_FLOOR_WAD = 5e16; // 0.05e18

    /// @notice Linear ramp length: 3 months of clean record from start → floor.
    uint256 public constant RAMP_DURATION_S = 90 days;

    /// @notice Bond-exit winddown delay (HP-27).
    uint256 public constant WINDDOWN_DELAY_S = 7 days;

    /// @notice Declared-% change gate (HP-5).
    uint256 public constant DECLARE_GATE_S = 7 days;

    /// @notice Payment-rate bucket width: 0.5% in WAD (HP-25).
    uint256 public constant BUCKET_WIDTH_WAD = 5e15; // 0.5% == 0.5e16

    /// @notice Top bucket index: rates at or above 1000% annualized (2000 ×
    ///         0.5%) collapse into one bucket. Bounds `_maxSeenBucket` and
    ///         therefore every bucket walk — without it a dust-AUM vault with
    ///         any trailing payment maps to an index near 1e27 and permanently
    ///         out-of-gasses the walk (Bug08). Runaway-rate vaults are already
    ///         excluded from rate discovery by the G4 de-minimis AUM floor, so
    ///         collapsing them together loses nothing.
    uint256 public constant MAX_BUCKET_INDEX = 2000;

    /// @notice Per-incident slash cap denominator: 10% of bond (HP-8).
    uint256 public constant SLASH_DIVISOR = 10;

    /// @notice Avoidance-rate genesis seed (HP-35 / §A11 pin): 1% in WAD
    ///         (DECIMAL_FRACTIONAL/yr, same units as `ratesConfig.baseInterestRate`).
    ///         Seeded ONCE in `initialize`; thereafter the avoidance rate is
    ///         discovered from the lowest 0.5% bucket (HP-35b) or held-last.
    uint256 public constant GENESIS_AVOIDANCE_RATE_WAD = 1e16;

    /// @notice De-minimis floor for the avoidance-rate discovery set (HP-35 /
    ///         G4): a member must hold at least this fraction of TOTAL
    ///         redemption-exposed AUM to help set the borrower rate, so a dust
    ///         vault cannot drag the rate. 3% in bps (owner; stress-tested).
    ///         Gaming it then costs ≥3% of exposed TVL in bonded capital.
    uint256 public constant MIN_AUM_DISCOVERY_BPS = 300;

    /// @notice Trailing realized-payment ring buffer: 30 daily slots.
    uint256 public constant PAYMENT_SLOTS = 30;
    uint256 public constant SLOT_DURATION_S = 1 days;
    /// @notice Trailing window covered by the ring buffer (seconds).
    uint256 public constant PAYMENT_WINDOW_S = PAYMENT_SLOTS * SLOT_DURATION_S;

    // -----------------------------------------------------------------
    // Immutable wiring
    // -----------------------------------------------------------------

    /// @notice The CDT ERC20 — bonds are pulled and slashed in this token.
    IERC20 public immutable cdt;

    // -----------------------------------------------------------------
    // SET-ONCE cross-organ wiring (house sink pattern)
    // -----------------------------------------------------------------

    /// @notice RevenueDistributor — slashed bond CDT routes here. Required.
    address public revenueDistributor;
    /// @notice DeploymentVaultFactory — `list()` gate. Required.
    address public vaultFactory;
    /// @notice Redemption engine (W3) — the SOLE slasher. May be zero until W3
    ///         ships; while zero, `slash` reverts `NotRedemptionEngine`
    ///         (never a silent no-op).
    address public redemptionEngine;
    /// @notice CuratorAllocator — the SOLE writer of the tracked-AUM ledger.
    ///         Required (non-zero). The ledger is written by a protocol ORGAN,
    ///         never by a vault: the organ moves the capital and stamps the
    ///         ledger in the SAME transaction, so the number cannot be asserted
    ///         by the thing being measured. Same shape as the Transmuter's
    ///         `drawnOf` (contracts/Transmuter.sol:1959), where the Transmuter —
    ///         not the vault — records what the vault drew.
    ///
    ///         DEPLOY ORDER: registry constructor → `new CuratorAllocator(registry)`
    ///         → `registry.initialize(..., allocator)`. The allocator needs the
    ///         registry ADDRESS only, which exists before `initialize` runs, so
    ///         the cycle resolves without a second setter.
    address public curatorAllocator;

    /// @notice The bytes32 collateral denom that slashed-bond CDT is attributed
    ///         under at the RevenueDistributor. Configured EXPLICITLY (owner
    ///         setter for deploy wiring / governance timelock field
    ///         "curator.served_asset_denom" thereafter) — NEVER derived from a
    ///         vault. Rationale: the failure a slash compensates is uniformly
    ///         "failed to deliver the SERVED asset" (RedemptionEngine.sol:70),
    ///         and a vault's deposit `asset()` can differ from the served asset
    ///         (G9, vaults/CuratorVault.sol:42-44) with NO address→denom reverse
    ///         lookup anywhere, so a vault-derived key would be wrong. Mirrors
    ///         the Transmuter's explicit `paired_asset_denom` config. Unset
    ///         (bytes32(0)) ⇒ `slash` skips attribution and emits
    ///         `SlashRevenueUnattributed` (it NEVER reverts — slashing liveness
    ///         is sacred).
    bytes32 public servedAssetDenom;

    // -----------------------------------------------------------------
    // Per-vault state
    // -----------------------------------------------------------------

    /// @notice Listing flag.
    mapping(address => bool) public isListed;
    /// @notice Segregated bond CDT per vault (own accounting; non-yielding;
    ///         never counted as anything else).
    mapping(address => uint256) public bondOf;
    /// @notice Sum of all live bonds == the CDT the contract holds for bonds.
    uint256 public totalBonded;

    /// @notice Timestamp of the last ramp reset = listing OR last slash
    ///         ("lastSlashOrListing"). Zero ⇒ not listed.
    mapping(address => uint64) public lastRampReset;

    /// @notice Declared payment % (WAD) + the last declare timestamp (7d gate).
    mapping(address => uint256) public declaredRate;
    mapping(address => uint64) public lastDeclareTime;

    /// @notice PROTOCOL-TRACKED AUM (CDT-value WAD) — owner ruling T3, closes
    ///         R15. Flow-accumulated from capital the PROTOCOL ITSELF ROUTED,
    ///         written ONLY by the `curatorAllocator` organ (`creditAum` when it
    ///         routes principal into a vault, `debitAum` when it routes principal
    ///         back out), and NEVER level-set from a vault's `totalAssets()`
    ///         mark.
    ///
    ///         WHAT THIS MEASURES: principal the protocol routed IN through the
    ///         allocator, net of the principal it routed OUT. NOT marked value,
    ///         and NOT "everything the vault holds". Venue yield does not credit
    ///         it, because yield is a mark and marks are the attack surface —
    ///         the whole point is that no external valuation reaches this number.
    ///
    ///         CONTAINMENT RULE (deliberate, not an oversight): capital that did
    ///         not enter through a tracked path does not count. A direct EOA
    ///         `deposit()` straight to a vault earns the vault ZERO tracked AUM.
    ///         That is the design: AUM is a claim about protocol-routed capital,
    ///         and only the organ that moved the capital may assert it. The
    ///         alternative — letting the vault report its own inflows — puts the
    ///         measured back in charge of the measurement, which is the class of
    ///         defect T3 exists to remove. A curator who wants ranking credit
    ///         must take protocol-routed capital.
    ///
    ///         The error direction is deliberate: un-routed capital UNDER-states
    ///         AUM, and a lower denominator with no payments still lands the
    ///         vault in bucket 0 (`realizedRate` returns 0 at denom 0 — the R15
    ///         inversion), i.e. redeemed FIRST. Under-measurement costs the
    ///         vault, never the protocol.
    ///
    ///         WHY (R15): the predecessor `reportedAum` was written by
    ///         `setAum(totalAssets())`, and `totalAssets()` sums
    ///         `IERC4626(venue).convertToAssets(...)` over curator-CHOSEN
    ///         venues. A venue that marks itself down drives the ranking
    ///         denominator toward zero, and the old `denom == 0 ⇒ denom = 1`
    ///         clamp turned that into an unbounded `realizedRate` — i.e. the
    ///         TOP of the redemption ladder, bought for free. That is the
    ///         `assets ÷ shares` primitive behind dTRINITY (2026-03, Aave
    ///         `liquidityIndex` inflated 6.2e6× and permanently), Cream/yUSD
    ///         ($130M), Resupply ($9.8M), Morpho PT-reUSD ($36.4M) and Makina
    ///         (2026-01). Removing the mark from the rate path removes the grip.
    ///
    ///         TRUST BOUNDARY (stated honestly): this is not trustless AUM. It
    ///         moves the boundary from curator-chosen VENUE MARKS to
    ///         protocol-authored VAULT BYTECODE — a listed vault is
    ///         factory-gated (`list`, below), so the curator cannot under-credit
    ///         without rewriting code they do not control. Smaller boundary, not
    ///         no boundary.
    mapping(address => uint256) public trackedAum;

    /// @notice Cumulative gross inflow / outflow ever observed for a vault
    ///         (both monotone). `trackedInflow - trackedOutflow == trackedAum`
    ///         is the ledger-conservation invariant; they are kept separately so
    ///         the class detector can assert the denominator is never driven
    ///         below net tracked inflow.
    mapping(address => uint256) public trackedInflow;
    mapping(address => uint256) public trackedOutflow;

    /// @notice Trailing-payment ring buffer: `_slotDay` tags each slot with the
    ///         day-index it holds; `_slotAmount` is that day's CDT total. A
    ///         write to a slot whose tag is stale resets it first, so days
    ///         outside the window are naturally excluded from the trailing sum.
    mapping(address => uint64[PAYMENT_SLOTS]) private _slotDay;
    mapping(address => uint256[PAYMENT_SLOTS]) private _slotAmount;

    /// @notice Pending bond-exit winddown (HP-27).
    struct Unbond {
        bool active;
        uint256 newCap;
        uint64 readyTime;
    }

    mapping(address => Unbond) public pendingUnbond;

    // -----------------------------------------------------------------
    // Bucket membership sets (HP-25) — per-bucket address sets, refreshed
    // on recordPayment / creditAum / debitAum / pokeRank. `bucketMembers` reads the last
    // SETTLED assignment (HP-38c), while `bucketOf` is the live ex-ante view.
    // -----------------------------------------------------------------

    mapping(uint256 => address[]) private _bucketList;
    mapping(uint256 => mapping(address => uint256)) private _bucketPos; // 1-indexed
    /// @notice The bucket a vault currently sits in (its set membership).
    mapping(address => uint256) public bucketIndexOf;
    /// @notice Whether the vault is currently a member of any bucket set.
    mapping(address => bool) public inBucketSet;

    /// @notice Enumerable listing (bounded by the factory-vault count).
    address[] public allVaults;

    // -----------------------------------------------------------------
    // Avoidance rate (IAvoidanceRateSource, HP-35 / HP-35b)
    // -----------------------------------------------------------------

    /// @notice Sentinel for "no non-empty bucket" (the hint below).
    uint256 private constant NO_BUCKET = type(uint256).max;

    /// @notice Last discovered avoidance rate (WAD, DECIMAL_FRACTIONAL/yr).
    ///         Seeded to GENESIS_AVOIDANCE_RATE_WAD in `initialize` and
    ///         refreshed on the bucket-mutation path. A stored read can never
    ///         revert — deliberate, since Cdp's rate seam HARD-REVERTS if a
    ///         wired source reverts (contracts/Cdp.sol:4160-4169).
    uint256 private _lastAvoidanceRate;

    /// @notice Σ trackedAum over redemption-EXPOSED listed vaults — the
    ///         denominator for the de-minimis discovery floor (G4). Maintained
    ///         on every tracked-AUM delta for exposed vaults.
    uint256 private _totalExposedAum;

    /// @notice Lowest non-empty bucket index (hint), or NO_BUCKET when every
    ///         bucket set is empty. Maintained O(1) on add; on the rare event
    ///         that the minimum bucket empties, advanced by a forward scan
    ///         bounded by `_maxSeenBucket` (never a scan of ALL buckets).
    uint256 private _minNonEmptyBucket = NO_BUCKET;
    /// @notice Highest bucket index ever populated (monotone) — the upper
    ///         bound for the forward scan that re-finds the minimum.
    uint256 private _maxSeenBucket;

    /// @notice Redemption-exposure classification captured at `list()`
    ///         (HP-35): true ⇒ the vault participates in avoidance-rate
    ///         discovery; false ⇒ CDT-denominated (asset()==cdt), excluded
    ///         from SETTING the rate. Bucket membership is unaffected — only
    ///         the avoidance computation filters on this flag.
    mapping(address => bool) public redemptionExposed;

    // -----------------------------------------------------------------
    // Errors
    // -----------------------------------------------------------------

    error NotFactoryVault(address vault);
    error AlreadyListed(address vault);
    error NotListedError(address vault);
    error NotVault(address caller, address vault);
    error ZeroAmount();
    error DeclareGateActive(uint64 nextAllowedAt);
    error InvalidNewCap(uint256 newCap, uint256 currentCap);
    error NoPendingUnbond(address vault);
    error UnbondNotReady(uint64 readyTime);
    error AumExceedsCap(uint256 trackedAum, uint256 newCap);
    error NotRedemptionEngine(address caller);
    /// @notice The tracked-AUM ledger is organ-only: `creditAum` / `debitAum`
    ///         accept the CuratorAllocator and nothing else — not the vault,
    ///         not the curator, not the owner.
    error NotCuratorAllocator(address caller);

    error InvariantViolation_bond_conservation();
    error InvariantViolation_owner_governance_distinct();
    error InvariantViolation_ramp_bounded();
    error InvariantViolation_bond_curve_bounded();
    error InvariantViolation_cap_monotone();

    // -----------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------

    event Listed(address indexed vault);
    event BondPosted(address indexed vault, address indexed payer, uint256 amount, uint256 newBond);
    event UnbondBegun(address indexed vault, uint256 newCap, uint64 readyTime);
    event UnbondCompleted(address indexed vault, uint256 newCap, uint256 released);
    event PaymentRecorded(address indexed vault, uint256 amount, uint256 trailingTotal);
    event RateDeclared(address indexed vault, uint256 rateWad);
    /// @notice An OBSERVED inflow was credited to tracked AUM (T3/R15).
    event AumCredited(address indexed vault, uint256 amount, uint256 newTrackedAum);
    /// @notice An OBSERVED outflow/shortfall was debited from tracked AUM.
    event AumDebited(address indexed vault, uint256 amount, uint256 newTrackedAum);
    event BucketChanged(address indexed vault, uint256 previous, uint256 current);
    event Slashed(address indexed vault, uint256 failedAmount, uint256 slashed, uint256 newBond);
    /// @notice The served-asset denom used to attribute slash revenue changed.
    event ServedAssetDenomSet(bytes32 denom);
    /// @notice A slash could not attribute its CDT because `servedAssetDenom`
    ///         was unset: the CDT was transferred to the RevenueDistributor but
    ///         NOT recorded, so it sits there unattributed until the denom is
    ///         configured (then a permissionless flush can deliver it).
    event SlashRevenueUnattributed(address indexed vault, uint256 slashed);

    // -----------------------------------------------------------------
    // Modifiers
    // -----------------------------------------------------------------

    /// @notice Sole slasher = the redemption engine. Reverts (never no-ops)
    ///         while the engine is unwired.
    modifier onlyRedemptionEngine() {
        if (redemptionEngine == address(0) || msg.sender != redemptionEngine) {
            revert NotRedemptionEngine(msg.sender);
        }
        _;
    }

    // -----------------------------------------------------------------
    // Constructor + SET-ONCE init
    // -----------------------------------------------------------------

    /// @param owner_      Owner (admin role).
    /// @param governance_ Governance (must differ from owner).
    /// @param cdt_        The CDT ERC20.
    constructor(address owner_, address governance_, IERC20 cdt_) {
        _initAccessControl(owner_, governance_);
        if (address(cdt_) == address(0)) revert ZeroAddress();
        cdt = cdt_;
    }

    /// @notice One-shot cross-organ wiring (house SET-ONCE pattern).
    /// @param revenueDistributor_ Slash-routing sink. REQUIRED (non-zero).
    /// @param vaultFactory_       Listing gate. REQUIRED (non-zero).
    /// @param redemptionEngine_   Sole slasher. OPTIONAL — may be zero until W3
    ///                            ships; `slash` reverts while it is zero.
    /// @param curatorAllocator_   Sole writer of the tracked-AUM ledger.
    ///                            REQUIRED (non-zero): unlike the redemption
    ///                            engine, a zero allocator does not degrade one
    ///                            optional path — it makes the ranking
    ///                            DENOMINATOR permanently unwritable, so every
    ///                            listed vault would sit at bucket 0 forever.
    ///                            Deploy the allocator against this registry's
    ///                            address first (see `curatorAllocator`).
    function initialize(
        address revenueDistributor_,
        address vaultFactory_,
        address redemptionEngine_,
        address curatorAllocator_
    ) external onlyOwner {
        if (_initialized) revert AlreadyInitialized();
        if (
            revenueDistributor_ == address(0) || vaultFactory_ == address(0)
                || curatorAllocator_ == address(0)
        ) revert ZeroAddress();

        revenueDistributor = revenueDistributor_;
        vaultFactory = vaultFactory_;
        redemptionEngine = redemptionEngine_; // may be zero
        curatorAllocator = curatorAllocator_;

        // Genesis avoidance-rate seed (§A11 pin). SET-ONCE holds because
        // `initialize` is one-shot; thereafter discovery / hold-last governs.
        _lastAvoidanceRate = GENESIS_AVOIDANCE_RATE_WAD;

        _initialized = true;
        emit Initialized(msg.sender);
        _checkInvariants();
    }

    /// @notice Owner sets the served-asset denom that slash revenue is
    ///         attributed under at the RevenueDistributor (see
    ///         `servedAssetDenom`). Immediate (owner) so it can be wired
    ///         alongside `initialize` at deploy time; post-renounce, governance
    ///         adjusts it through the "curator.served_asset_denom" timelock
    ///         field. Not gated on `_initialized`.
    function setServedAssetDenom(bytes32 denom) external onlyOwner {
        servedAssetDenom = denom;
        emit ServedAssetDenomSet(denom);
    }

    // =================================================================
    // Listing + bond
    // =================================================================

    /// @inheritdoc ICuratorRegistry
    /// @dev Permissionless, but `vault` must be a factory-recognized instance
    ///      and not already listed. Grants the bond-free base cap and starts
    ///      the reputation clock.
    function list(address vault) external whenInitialized nonReentrant {
        if (!IFactoryView(vaultFactory).isFactoryVault(vault)) revert NotFactoryVault(vault);
        if (isListed[vault]) revert AlreadyListed(vault);

        isListed[vault] = true;
        lastRampReset[vault] = uint64(block.timestamp);
        allVaults.push(vault);

        // Classify redemption exposure ONCE at listing (HP-35): CDT-denominated
        // vaults are excluded from SETTING the avoidance rate.
        redemptionExposed[vault] = _isRedemptionExposed(vault);

        // A fresh vault has zero realized payments ⇒ bucket 0.
        _bucketAdd(0, vault);
        bucketIndexOf[vault] = 0;
        inBucketSet[vault] = true;

        emit Listed(vault);
        _checkInvariants();
    }

    /// @inheritdoc ICuratorRegistry
    /// @dev Permissionless payer; the CDT is pulled from `msg.sender` and held
    ///      as segregated bond for `vault`. Does NOT touch the ramp clock (only
    ///      a slash resets reputation).
    function postBond(address vault, uint256 cdtAmount) external nonReentrant {
        if (!isListed[vault]) revert NotListedError(vault);
        if (cdtAmount == 0) revert ZeroAmount();

        cdt.safeTransferFrom(msg.sender, address(this), cdtAmount);
        bondOf[vault] += cdtAmount;
        totalBonded += cdtAmount;

        _assertVaultBounds(vault);
        emit BondPosted(vault, msg.sender, cdtAmount, bondOf[vault]);
        _checkInvariants();
    }

    /// @inheritdoc ICuratorRegistry
    /// @dev Auth: the vault itself. Declares a lower AUM cap; the bond becomes
    ///      releasable after `WINDDOWN_DELAY_S` provided the reported AUM has
    ///      wound down to at or below `newCap` (checked at completion).
    function beginUnbond(address vault, uint256 newCap) external {
        if (msg.sender != vault) revert NotVault(msg.sender, vault);
        if (!isListed[vault]) revert NotListedError(vault);

        uint256 currentCap = aumCap(vault);
        if (newCap >= currentCap) revert InvalidNewCap(newCap, currentCap);

        uint64 readyTime = uint64(block.timestamp + WINDDOWN_DELAY_S);
        pendingUnbond[vault] = Unbond({active: true, newCap: newCap, readyTime: readyTime});
        emit UnbondBegun(vault, newCap, readyTime);
    }

    /// @inheritdoc ICuratorRegistry
    /// @dev Auth: the vault itself. Reverts before the delay elapses, or while
    ///      the reported AUM still exceeds the declared cap. Releases the bond
    ///      no longer required to support `newCap` at the vault's current
    ///      reputation clock, and returns it to the vault.
    function completeUnbond(address vault) external nonReentrant {
        if (msg.sender != vault) revert NotVault(msg.sender, vault);
        Unbond memory u = pendingUnbond[vault];
        if (!u.active) revert NoPendingUnbond(vault);
        if (block.timestamp < u.readyTime) revert UnbondNotReady(u.readyTime);
        if (trackedAum[vault] > u.newCap) revert AumExceedsCap(trackedAum[vault], u.newCap);

        // Bond required to support `newCap` at the current curve.
        uint256 curve = bondCurveWad(rampOf(vault));
        uint256 requiredBond =
            u.newCap <= BASE_CAP ? 0 : MembraneMath.mulRatio(u.newCap - BASE_CAP, curve, MembraneConstants.DECIMAL_FRACTIONAL);
        uint256 current = bondOf[vault];
        if (requiredBond > current) requiredBond = current; // defensive clamp

        uint256 released = current - requiredBond;
        bondOf[vault] = requiredBond;
        totalBonded -= released;
        delete pendingUnbond[vault];

        if (released > 0) {
            cdt.safeTransfer(vault, released);
        }

        _assertVaultBounds(vault);
        emit UnbondCompleted(vault, u.newCap, released);
        _checkInvariants();
    }

    /// @inheritdoc ICuratorRegistry
    function aumCap(address vault) public view returns (uint256) {
        if (!isListed[vault]) return 0;
        uint256 curve = bondCurveWad(rampOf(vault));
        // incremental cap = bonded × 1e18 / curve
        uint256 incremental = MembraneMath.mulRatio(bondOf[vault], MembraneConstants.DECIMAL_FRACTIONAL, curve);
        return BASE_CAP + incremental;
    }

    /// @notice Bond-curve value (WAD) at reputation-clock progress `ramp`:
    ///         linearly interpolates START (20%) → FLOOR (5%) over [0, 1e18].
    function bondCurveWad(uint256 ramp) public pure returns (uint256) {
        if (ramp >= MembraneConstants.DECIMAL_FRACTIONAL) return BOND_CURVE_FLOOR_WAD;
        uint256 drop = MembraneMath.mulRatio(BOND_CURVE_START_WAD - BOND_CURVE_FLOOR_WAD, ramp, MembraneConstants.DECIMAL_FRACTIONAL);
        return BOND_CURVE_START_WAD - drop;
    }

    /// @inheritdoc ICuratorRegistry
    function rampOf(address vault) public view returns (uint256) {
        uint64 start = lastRampReset[vault];
        if (start == 0) return 0;
        uint256 elapsed = block.timestamp - start;
        if (elapsed >= RAMP_DURATION_S) return MembraneConstants.DECIMAL_FRACTIONAL;
        return elapsed * MembraneConstants.DECIMAL_FRACTIONAL / RAMP_DURATION_S;
    }

    // =================================================================
    // Payment ranking
    // =================================================================

    /// @inheritdoc ICuratorRegistry
    /// @dev Auth: the vault records its OWN settled payments
    ///      (`msg.sender == vault && isListed`). Pure bookkeeping — the CDT was
    ///      already transferred to the RevenueDistributor by the vault's
    ///      `settleProtocolPayment`. Refreshes the vault's bucket.
    function recordPayment(address vault, uint256 cdtAmount) external {
        if (msg.sender != vault || !isListed[vault]) revert NotVault(msg.sender, vault);
        if (cdtAmount == 0) revert ZeroAmount();

        uint256 day = block.timestamp / SLOT_DURATION_S;
        uint256 idx = day % PAYMENT_SLOTS;
        if (_slotDay[vault][idx] != day) {
            _slotDay[vault][idx] = uint64(day);
            _slotAmount[vault][idx] = 0;
        }
        _slotAmount[vault][idx] += cdtAmount;

        _recomputeBucket(vault);
        emit PaymentRecorded(vault, cdtAmount, _trailingPayments(vault));
    }

    /// @notice Credit principal the ALLOCATOR routed into `vault` (T3/R15).
    /// @dev Auth: `curatorAllocator` ONLY — the organ that moved the capital,
    ///      stamping the ledger in the same transaction the value moves. The
    ///      vault may NOT call this. A vault reporting its own inflows put the
    ///      measured subject in charge of the measurement; the allocator is a
    ///      protocol contract whose credit is backed by an ERC-20 transfer it
    ///      just performed, which is the whole point of the organ rule.
    ///
    ///      This takes a FLOW, never a LEVEL — there is deliberately no way to
    ///      write the ledger to an arbitrary number, and `setAum(totalAssets())`
    ///      was deleted rather than validated, because any level-setter
    ///      re-admits the mark that R15 exploits.
    ///
    ///      `aumCap` is deliberately NOT enforced here. The cap bounds AUM from
    ///      ABOVE; R15 is a FLOOR defect. Enforcing it on the credit path would
    ///      make allocations revert at the cap — a liveness change that closes
    ///      nothing R15-shaped. (R13, superseded by T3 as the fix.)
    function creditAum(address vault, uint256 amount) external {
        if (msg.sender != curatorAllocator) revert NotCuratorAllocator(msg.sender);
        if (!isListed[vault]) revert NotListedError(vault);
        if (amount == 0) revert ZeroAmount();
        trackedInflow[vault] += amount;
        uint256 next = trackedAum[vault] + amount;
        _writeTrackedAum(vault, next);
        emit AumCredited(vault, amount, next);
    }

    /// @notice Debit principal the ALLOCATOR routed back out of `vault`.
    /// @dev Auth: `curatorAllocator` ONLY, at the moment the capital actually
    ///      leaves. Clamped at the current balance rather than reverting: a
    ///      vault whose routed outflows exceed its routed inflows is already at
    ///      zero, and bricking the unwind path would trap capital to defend a
    ///      ranking number. The clamp only ever floors the ledger at zero, and
    ///      `trackedOutflow` records the APPLIED amount, so
    ///      `trackedInflow - trackedOutflow == trackedAum` still holds exactly.
    ///
    ///      The allocator debits routed PRINCIPAL, never realized `assets` — see
    ///      `CuratorAllocator.unwind`, where debiting the marked exit value would
    ///      let a profitable exit drive `trackedAum` below what was routed in,
    ///      re-opening the R15 direction from the other side.
    function debitAum(address vault, uint256 amount) external {
        if (msg.sender != curatorAllocator) revert NotCuratorAllocator(msg.sender);
        if (!isListed[vault]) revert NotListedError(vault);
        if (amount == 0) revert ZeroAmount();
        uint256 current = trackedAum[vault];
        uint256 applied = amount > current ? current : amount;
        trackedOutflow[vault] += applied;
        uint256 next = current - applied;
        _writeTrackedAum(vault, next);
        emit AumDebited(vault, applied, next);
    }

    /// @inheritdoc ICuratorRegistry
    /// @dev Auth: the vault itself. The declared % is informational (UIs);
    ///      ranking uses the TRAILING REALIZED rate, not this value. Gated 7d.
    function declareRate(address vault, uint256 rateWad) external {
        if (msg.sender != vault || !isListed[vault]) revert NotVault(msg.sender, vault);
        uint64 last = lastDeclareTime[vault];
        if (last != 0 && block.timestamp < last + DECLARE_GATE_S) {
            revert DeclareGateActive(last + uint64(DECLARE_GATE_S));
        }
        declaredRate[vault] = rateWad;
        lastDeclareTime[vault] = uint64(block.timestamp);
        emit RateDeclared(vault, rateWad);
    }

    /// @notice THE rate denominator (T3/R15). The SEAM: every consumer reads
    ///         this, never `trackedAum` directly, so the denominator definition
    ///         stays in ONE place and a future change to it cannot be bypassed
    ///         by a caller that went around it. Other workstreams call this
    ///         function — do not inline it away.
    /// @dev Currently the live organ-written ledger, verbatim. The 30-day AUM
    ///      high-water floor that used to sit here was DELETED by owner ruling:
    ///      with the ledger written by the allocator organ (which cannot be
    ///      driven by a venue mark), venue-shortfall miscounts are ACCEPTED and
    ///      no mark-based correction belongs anywhere in this path.
    function rateDenominator(address vault) public view returns (uint256) {
        return trackedAum[vault];
    }

    /// @inheritdoc ICuratorRegistry
    /// @dev `trailingPayments × 1e18 × YEAR / window / rateDenominator`,
    ///      annualized WAD. Computed in two `mulDiv` steps to stay overflow-safe.
    function realizedRate(address vault) public view returns (uint256) {
        uint256 trailing = _trailingPayments(vault);
        if (trailing == 0) return 0;
        uint256 denom = rateDenominator(vault);
        // R15 INVERSION. The predecessor clamped `denom = 1` here, which made a
        // vault with no measured capital produce a near-infinite rate — the TOP
        // of the redemption ladder, i.e. redeemed LAST, for free. Untracked
        // capital now yields NO rate: bucket 0, redeemed FIRST. Unmeasured
        // capital gets the worst rung, never the best. Do not restore the clamp.
        if (denom == 0) return 0;
        // annualized = trailing × SECONDS_PER_YEAR / window
        uint256 annualized = MembraneMath.mulRatio(trailing, MembraneMath.SECONDS_PER_YEAR, PAYMENT_WINDOW_S);
        // rate = annualized × 1e18 / aum
        return MembraneMath.mulRatio(annualized, MembraneConstants.DECIMAL_FRACTIONAL, denom);
    }

    /// @inheritdoc ICuratorRegistry
    /// @dev Clamped to `MAX_BUCKET_INDEX`: the index bounds every bucket walk
    ///      via `_maxSeenBucket`, so it must not scale with `realizedRate`
    ///      (a dust-AUM vault can push the raw rate near 1e42 — Bug08).
    function bucketOf(address vault) public view returns (uint256) {
        uint256 index = realizedRate(vault) / BUCKET_WIDTH_WAD;
        return index > MAX_BUCKET_INDEX ? MAX_BUCKET_INDEX : index;
    }

    /// @inheritdoc ICuratorRegistry
    /// @dev Reads the SETTLED bucket assignment (HP-38c): membership is
    ///      refreshed on `recordPayment` / `creditAum` / `debitAum` / `pokeRank`. Time-decay
    ///      between refreshes is reflected on the next such call (see
    ///      `pokeRank`); `bucketOf` is the live ex-ante view.
    function bucketMembers(uint256 index)
        external
        view
        returns (address[] memory vaults, uint256[] memory aums)
    {
        address[] storage list_ = _bucketList[index];
        uint256 n = list_.length;
        vaults = new address[](n);
        aums = new uint256[](n);
        for (uint256 i = 0; i < n; i++) {
            address v = list_[i];
            vaults[i] = v;
            aums[i] = trackedAum[v];
        }
    }

    /// @notice Lowest non-empty bucket index, or `NO_BUCKET` when the queue is
    ///         empty. The RedemptionEngine walks ASCENDING from here (HP-38c:
    ///         lowest realized-payment vaults redeemed first). O(1) hint.
    function lowestNonEmptyBucket() external view returns (uint256) {
        return _minNonEmptyBucket;
    }

    /// @notice Highest bucket index ever populated — the walk's upper bound.
    function highestSeenBucket() external view returns (uint256) {
        return _maxSeenBucket;
    }

    /// @notice The `NO_BUCKET` sentinel value, so a walker can detect "empty".
    function noBucketSentinel() external pure returns (uint256) {
        return NO_BUCKET;
    }

    /// @inheritdoc IAvoidanceRateSource
    /// @dev Stored read — NEVER reverts (Cdp's seam hard-reverts on a reverting
    ///      source; a view over stored state is the safe shape, HP-35b).
    function avoidanceRate() external view returns (uint256) {
        return _lastAvoidanceRate;
    }

    /// @notice Permissionless refresh of a vault's settled bucket assignment —
    ///         reconciles the membership set with the live `bucketOf` after
    ///         time-decay of trailing payments (which no transaction triggers
    ///         on its own). Cheap; safe to crank before a redemption walk.
    function pokeRank(address vault) external {
        if (!isListed[vault]) revert NotListedError(vault);
        _recomputeBucket(vault);
    }

    // =================================================================
    // Slash (redemption-engine only)
    // =================================================================

    /// @inheritdoc ICuratorRegistry
    /// @dev HP-8: `slashed = min(failedAmount, bond/10)`; the CDT is
    ///      transferred to the RevenueDistributor and recorded under the
    ///      configured `servedAssetDenom`; the reputation clock resets. The
    ///      below-market AND failure conjunction is established by the engine's
    ///      ascending bucket walk (design memo decision #2), not adjudicated
    ///      here.
    ///
    ///      ATTRIBUTION KEY (was the bug): this used to hard-key revenue under
    ///      `bytes32("CDT")`. Under collect-on-repay that key is UNDELIVERABLE —
    ///      CDT can never be onboarded as its own collateral, so the tranche
    ///      legs fail `Transmuter._requireValidCollateralAsset`, the disco leg
    ///      reverts `NoClaimantsForAsset`, and everything past the founder skim
    ///      parks PERMANENTLY in the distributor's held* ledgers. We now key on
    ///      the explicitly-configured SERVED-asset denom. A vault-derived key
    ///      (e.g. `vault.asset()`) would be wrong: per G9
    ///      (vaults/CuratorVault.sol:42-44) a vault's deposit asset can differ
    ///      from the served asset, and no address→denom reverse lookup exists.
    ///      If `servedAssetDenom` is unset (bytes32(0)) the slash still proceeds
    ///      but SKIPS `recordRevenue` and emits `SlashRevenueUnattributed`
    ///      (attributing under a zero key would be silent misfiling).
    ///      DEPLOY WIRING: the registry must be allowlisted via
    ///      `RevenueDistributor.setRevenueSource(this, true)` or `recordRevenue`
    ///      reverts `NotAuthorized`.
    function slash(address vault, uint256 failedAmount)
        external
        onlyRedemptionEngine
        nonReentrant
        returns (uint256 slashed)
    {
        uint256 bond = bondOf[vault];
        uint256 cap = bond / SLASH_DIVISOR;
        slashed = failedAmount > cap ? cap : failedAmount;

        if (slashed > 0) {
            bondOf[vault] = bond - slashed;
            totalBonded -= slashed;
            cdt.safeTransfer(revenueDistributor, slashed);
            bytes32 denom = servedAssetDenom;
            if (denom != bytes32(0)) {
                IRevDistRevenueRouter(revenueDistributor).recordRevenue(denom, slashed);
            } else {
                // Denom unset: attributing under a zero key is silent misfiling,
                // so SKIP recordRevenue — but NEVER revert (slashing liveness is
                // sacred). The CDT already sits at the distributor unattributed;
                // the event surfaces it, and setting the denom + a permissionless
                // flush recovers it.
                emit SlashRevenueUnattributed(vault, slashed);
            }
        }

        // Reset the reputation clock (HP-29: any slash resets the ramp).
        lastRampReset[vault] = uint64(block.timestamp);

        _assertVaultBounds(vault);
        emit Slashed(vault, failedAmount, slashed, bondOf[vault]);
        _checkInvariants();
    }

    // =================================================================
    // Views
    // =================================================================

    /// @notice Live trailing-payment total over the ring buffer window.
    function trailingPayments(address vault) external view returns (uint256) {
        return _trailingPayments(vault);
    }

    function allVaultsLength() external view returns (uint256) {
        return allVaults.length;
    }

    // =================================================================
    // Internals — ring buffer
    // =================================================================

    function _trailingPayments(address vault) internal view returns (uint256 sum) {
        uint256 day = block.timestamp / SLOT_DURATION_S;
        uint256 minDay = day + 1 >= PAYMENT_SLOTS ? day + 1 - PAYMENT_SLOTS : 0;
        uint64[PAYMENT_SLOTS] storage days_ = _slotDay[vault];
        uint256[PAYMENT_SLOTS] storage amts = _slotAmount[vault];
        for (uint256 i = 0; i < PAYMENT_SLOTS; i++) {
            uint256 d = days_[i];
            if (d >= minDay && d <= day) {
                sum += amts[i];
            }
        }
    }

    // =================================================================
    // Internals — tracked-AUM ledger (T3 / R15)
    // =================================================================

    /// @dev The SINGLE writer of `trackedAum`. Both allocator entrypoints funnel
    ///      through here so the exposed-total and the bucket refresh can never
    ///      be updated out of step with the ledger.
    function _writeTrackedAum(address vault, uint256 next) internal {
        // Maintain the exposed-AUM running total (G4 discovery denominator).
        if (redemptionExposed[vault]) {
            _totalExposedAum = _totalExposedAum - trackedAum[vault] + next;
        }
        trackedAum[vault] = next;
        _recomputeBucket(vault);
    }

    // =================================================================
    // Internals — bucket membership
    // =================================================================

    function _recomputeBucket(address vault) internal {
        uint256 target = bucketOf(vault);
        if (!inBucketSet[vault]) {
            _bucketAdd(target, vault);
            bucketIndexOf[vault] = target;
            inBucketSet[vault] = true;
            emit BucketChanged(vault, target, target);
            _refreshAvoidanceRate();
            return;
        }
        uint256 previous = bucketIndexOf[vault];
        if (previous == target) {
            // Membership unchanged, but the underlying realized rate / AUM may
            // have moved within the same bucket — refresh so the AUM-weighted
            // rate tracks (e.g. a flow that keeps the vault in its bucket).
            _refreshAvoidanceRate();
            return;
        }
        _bucketRemove(previous, vault);
        _bucketAdd(target, vault);
        bucketIndexOf[vault] = target;
        emit BucketChanged(vault, previous, target);
        _refreshAvoidanceRate();
    }

    function _bucketAdd(uint256 index, address vault) internal {
        _bucketList[index].push(vault);
        _bucketPos[index][vault] = _bucketList[index].length; // 1-indexed
        // Hint maintenance (O(1)): a fresh member can only LOWER the minimum.
        if (index < _minNonEmptyBucket) _minNonEmptyBucket = index;
        if (index > _maxSeenBucket) _maxSeenBucket = index;
    }

    function _bucketRemove(uint256 index, address vault) internal {
        uint256 pos = _bucketPos[index][vault];
        if (pos == 0) return;
        uint256 lastPos = _bucketList[index].length;
        if (pos != lastPos) {
            address last = _bucketList[index][lastPos - 1];
            _bucketList[index][pos - 1] = last;
            _bucketPos[index][last] = pos;
        }
        _bucketList[index].pop();
        delete _bucketPos[index][vault];
        // If the current MINIMUM bucket just emptied, advance the hint by a
        // forward scan bounded by `_maxSeenBucket` (never all buckets; in
        // practice bucket indices are small annualized-rate fractions).
        if (index == _minNonEmptyBucket && _bucketList[index].length == 0) {
            _minNonEmptyBucket = _findMinNonEmpty(index + 1);
        }
    }

    /// @dev Forward scan for the lowest non-empty bucket at or above `from`,
    ///      bounded by the highest index ever populated. Returns NO_BUCKET when
    ///      none remain.
    function _findMinNonEmpty(uint256 from) internal view returns (uint256) {
        uint256 hi = _maxSeenBucket;
        for (uint256 i = from; i <= hi; i++) {
            if (_bucketList[i].length != 0) return i;
        }
        return NO_BUCKET;
    }

    /// @dev Recompute the avoidance rate (HP-35b): the AUM-weighted realized
    ///      rate of the redemption-EXPOSED members of the LOWEST non-empty
    ///      bucket. Reads exactly one bucket's (bounded) member list. Dust is
    ///      auto-handled by AUM-weighting; CDT-denominated members are skipped.
    ///      HOLD-LAST when that discovery set carries no AUM (leaves
    ///      `_lastAvoidanceRate` untouched — genesis seed persists at launch).
    function _refreshAvoidanceRate() internal {
        uint256 lo = _minNonEmptyBucket;
        if (lo == NO_BUCKET) return; // no bucket populated ⇒ hold-last
        uint256 hi = _maxSeenBucket;

        // De-minimis floor (G4): a discovery member must hold >= 3% of total
        // redemption-exposed AUM, so a dust vault cannot set the borrower rate.
        // A bucket whose only members are dust is passed over to the next bucket
        // with a qualifying member — the LOWEST MEANINGFUL bucket wins.
        uint256 minAum = (_totalExposedAum * MIN_AUM_DISCOVERY_BPS) / 10_000;

        for (uint256 b = lo; b <= hi; b++) {
            address[] storage members = _bucketList[b];
            uint256 n = members.length;
            uint256 weightedNumerator; // Σ realizedRate_i × aum_i
            uint256 totalAum; // Σ aum_i (exposed, ≥ minAum)
            for (uint256 i = 0; i < n; i++) {
                address v = members[i];
                if (!redemptionExposed[v]) continue; // HP-35: CDT vaults excluded
                uint256 aum = trackedAum[v];
                if (aum == 0 || aum < minAum) continue; // zero + dust skipped
                // realizedRate_i × aum_i == annualized trailing CDT payment,
                // bounded by real token amounts ⇒ no practical overflow.
                weightedNumerator += realizedRate(v) * aum;
                totalAum += aum;
            }
            if (totalAum > 0) {
                _lastAvoidanceRate = weightedNumerator / totalAum;
                return; // lowest bucket with a qualifying member wins
            }
        }
        // No bucket has a qualifying member ⇒ hold-last.
    }

    /// @dev Redemption-exposure probe (HP-35). A CuratorVault answers `asset()`;
    ///      asset()==cdt ⇒ CDT-denominated (NOT exposed). No `asset()` signal
    ///      (non-4626 address, e.g. a bare test address) defaults to EXPOSED —
    ///      safe because production listings are factory-gated to real vaults.
    function _isRedemptionExposed(address vault) internal view returns (bool) {
        if (vault.code.length == 0) return true; // no code ⇒ default exposed
        try IVaultAsset(vault).asset() returns (address a) {
            return a != address(cdt);
        } catch {
            return true; // unreadable asset() ⇒ default exposed
        }
    }

    // =================================================================
    // Internals — invariants
    // =================================================================

    /// @notice Per-vault bounds asserted on the money paths (mutation targets).
    function _assertVaultBounds(address vault) internal view {
        uint256 curve = bondCurveWad(rampOf(vault));
        if (!CuratorRegistryInvariants.inv_ramp_bounded(rampOf(vault))) {
            revert InvariantViolation_ramp_bounded();
        }
        if (!CuratorRegistryInvariants.inv_bond_curve_bounded(curve, BOND_CURVE_FLOOR_WAD, BOND_CURVE_START_WAD)) {
            revert InvariantViolation_bond_curve_bounded();
        }
        if (!CuratorRegistryInvariants.inv_cap_monotone(aumCap(vault), BASE_CAP)) {
            revert InvariantViolation_cap_monotone();
        }
    }

    /// @dev Cheap, O(1) whole-contract invariants — the last line of every
    ///      state-changing external in the house style.
    function _checkInvariants() private view {
        if (!CuratorRegistryInvariants.inv_bond_conservation(cdt.balanceOf(address(this)), totalBonded)) {
            revert InvariantViolation_bond_conservation();
        }
        if (!CuratorRegistryInvariants.inv_owner_governance_distinct(owner, governance)) {
            revert InvariantViolation_owner_governance_distinct();
        }
    }

    /// @inheritdoc MembraneAccessControl
    /// @dev Only ONE timelocked field: `curator.served_asset_denom`, the denom
    ///      slash revenue is attributed under (see `servedAssetDenom`). Every
    ///      bond-curve / slash parameter remains a code constant
    ///      (specs/CAPITAL_LOSS_SURFACE.md HP-A1/A2) — changing one is a contract
    ///      upgrade, not a param write.
    function _applyConfigChange(bytes32 fieldId, bytes memory newValue) internal override {
        if (fieldId == bytes32("curator.served_asset_denom")) {
            bytes32 denom = abi.decode(newValue, (bytes32));
            servedAssetDenom = denom;
            emit ServedAssetDenomSet(denom);
        } else {
            revert UnknownConfigField(fieldId);
        }
        _checkInvariants();
    }

    error UnknownConfigField(bytes32 fieldId);
}
