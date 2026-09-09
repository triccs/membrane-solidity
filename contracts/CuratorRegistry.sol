// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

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

/// @title  IVaultRedemptionCapable
/// @notice OPTIONAL self-classification probe (S5 multi-template): a template
///         whose deposit asset is neither CDT nor USD-side capital (e.g. the
///         MBRN-denominated `DiscoVault`) declares itself redemption-INCAPABLE
///         so the engine's bucket walk skips it instead of slashing a vault
///         that has no USDC to serve. Safe to trust: listings are factory-
///         gated to audited templates that hard-code the truthful answer;
///         vaults without the probe fall back to the `asset() != cdt` rule.
interface IVaultRedemptionCapable {
    function redemptionCapable() external view returns (bool);
}

/// @title  IVaultCurator
/// @notice Minimal read of a listed vault's curator role, used ONLY to resolve
///         the reported-loss subject when a slash path fires
///         `points.reportCuratorLoss`. Probed defensively (try/catch): a
///         non-standard listed vault that does not expose `curator()` simply
///         skips the points report — the bond slash itself never depends on it.
interface IVaultCurator {
    function curator() external view returns (address);
    function curatorAffiliate() external view returns (address);
}

/// @title  IPointsLossReport
/// @notice The PointsSystem loss hook. Wired so the registry's slash paths can
///         forfeit a curator's unvested RiskManager weight (L2) and feed the
///         L3 loss score. PointsSystem accepts the registry as a caller (the
///         auth trust root itself), alongside listed vaults.
interface IPointsLossReport {
    function reportCuratorLoss(address curator, uint256 lossRatioWad) external;
}

/// @title  CuratorRegistry
/// @notice Curator-layer M1 (docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md): listing,
///         bonds + AUM caps, the declared-APR ranking ledger with 0.5%
///         buckets, and bond slashing. PORT-ONLY — no Rust analogue.
///
///         Design anchors (stable IDs; economics fixed by the memo — not
///         re-derived here):
///         - HP-7/37c:  bond scales capacity. Bond-free base cap = 100_000e18
///           CDT-value; above it, `aumCap = BASE_CAP + bonded × 1e18 /
///           bondCurve(ramp)`, where `bondCurve` decays LINEARLY 20% → 5% over
///           90 days of clean record. Any slash resets the ramp clock.
///         - HP-5: ranking uses declared APR, ordered exactly within bounded
///           0.5%-point buckets. Declared-rate changes are gated 7 days.
///         - HP-8:  slash = min(failedAmount, 10% of bond) per incident; the
///           CDT routes through the RevenueDistributor, never to the lender.
///         - HP-25: ranking is bucketed into 0.5%-point declared-APR buckets
///           (code constant), ascending from the lowest declaration.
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
contract CuratorRegistry is ICuratorRegistry, IAvoidanceRateSource, MembraneAccessControl, ReentrancyGuard {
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

    /// @notice Top bucket index: declared rates at or above 1000% annualized
    ///         (2000 × 0.5%) collapse into one bucket. Bounds `_maxSeenBucket`
    ///         and therefore every bucket walk. Exact `(declaredRate,address)`
    ///         ordering is preserved inside the clamped bucket.
    uint256 public constant MAX_BUCKET_INDEX = 2000;

    /// @notice Per-incident slash cap denominator: 10% of bond (HP-8).
    uint256 public constant SLASH_DIVISOR = 10;

    /// @notice Avoidance-rate genesis seed (HP-35 / §A11 pin): 1% in WAD
    ///         (DECIMAL_FRACTIONAL/yr, same units as `ratesConfig.baseInterestRate`).
    ///         Seeded ONCE in `initialize`; thereafter the avoidance rate is
    ///         discovered from the cheapest 9% of exposed tracked AUM or held-last.
    uint256 public constant GENESIS_AVOIDANCE_RATE_WAD = 1e16;

    /// @notice Bound on the approved extra-factory set (S5 multi-factory) —
    ///         `list()` walks it once per listing.
    uint256 public constant MAX_EXTRA_FACTORIES = 8;

    /// @notice Exact cheapest-depth slice used for avoidance discovery: 9%.
    uint256 public constant DISCOVERY_DEPTH_BPS = 900;
    uint256 internal constant APR_ALLOWANCE_DENOMINATOR = 1e18 * 365 days;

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

    /// @notice Additional approved template factories (S5 multi-factory,
    ///         doc §6): the wrapped-family templates each ship their own
    ///         CREATE2 factory (`RuleVaultFactory` is 140 B from EIP-170 and
    ///         cannot absorb another embedded init code), so `list()` accepts
    ///         a vault recognized by the primary `vaultFactory` OR any factory
    ///         approved here. Launch-window wiring (`onlyOwner`, add-only) —
    ///         renounce freezes the set, matching the house SET-ONCE
    ///         semantics of `vaultFactory` itself.
    mapping(address => bool) public approvedFactory;
    address[] public extraFactories;
    /// @notice Redemption engine (W3) — the SOLE slasher. May be zero until W3
    ///         ships; while zero, `slash` reverts `NotRedemptionEngine`
    ///         (never a silent no-op).
    address public redemptionEngine;
    address public curatorAllocator;

    /// @notice PointsSystem — listed vaults read this to award their
    ///         curator's settled fee as RiskManager-class emission weight
    ///         (owner ruling 2026-08-19). May be zero (points unwired);
    ///         vaults treat zero as skip-the-award.
    address public pointsSystem;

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
    /// @notice Owner-reviewed vaults allowed to submit RiskManager points.
    ///         Listing remains permissionless; points authority does not.
    mapping(address => bool) public incentivesEnabled;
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
    mapping(address => uint256) public accruedAprAllowance;
    mapping(address => uint256) public aprAllowanceRemainder;
    mapping(address => uint64) public lastAllowanceCheckpoint;
    /// @notice Lifetime CDT actually delivered by each vault. Observability
    ///         only; declared APR is the canonical rank and discovery key.
    mapping(address => uint256) public totalPayments;

    /// @notice Allocator-routed principal (CDT-value WAD), written only by the wired
    ///         CuratorAllocator. Ranking denominator + redemption weight.
    mapping(address => uint256) public trackedAum;
    mapping(address => uint256) public trackedInflow;
    mapping(address => uint256) public trackedOutflow;
    mapping(address => bool) public rankDirty;

    /// @notice Pending bond-exit winddown (HP-27).
    struct Unbond {
        bool active;
        uint256 newCap;
        uint64 readyTime;
    }

    mapping(address => Unbond) public pendingUnbond;

    // -----------------------------------------------------------------
    // Bucket membership sets (HP-25) — per-bucket address sets, refreshed
    // on declaration / AUM changes / pokeRank. `bucketMembers` reads the last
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
    ///         on tracked-principal deltas for exposed vaults.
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
    error FactoryAlreadyApproved(address factory);
    error TooManyFactories();
    error NotListedError(address vault);
    error NotVault(address caller, address vault);
    error ZeroAmount();
    error DeclareGateActive(uint64 nextAllowedAt);
    error InvalidNewCap(uint256 newCap, uint256 currentCap);
    error NoPendingUnbond(address vault);
    error UnbondNotReady(uint64 readyTime);
    error AumExceedsCap(uint256 trackedAum, uint256 newCap);
    error NotRedemptionEngine(address caller);
    error NotCuratorAllocator(address caller);
    error InsufficientAprAllowance(uint256 available, uint256 requested);

    error InvariantViolation_bond_conservation();
    error InvariantViolation_owner_governance_distinct();
    error InvariantViolation_ramp_bounded();
    error InvariantViolation_bond_curve_bounded();
    error InvariantViolation_cap_monotone();

    // -----------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------

    event Listed(address indexed vault);
    event IncentivesEnabled(address indexed vault, bool enabled);
    event BondPosted(address indexed vault, address indexed payer, uint256 amount, uint256 newBond);
    event UnbondBegun(address indexed vault, uint256 newCap, uint64 readyTime);
    event UnbondCompleted(address indexed vault, uint256 newCap, uint256 released);
    event PaymentRecorded(address indexed vault, uint256 amount, uint256 cumulativeTotal);
    event RateDeclared(address indexed vault, uint256 rateWad);
    event AprAllowanceConsumed(address indexed vault, uint256 amount, uint256 remaining);
    event AumCredited(address indexed vault, uint256 amount, uint256 newTrackedAum);
    event AumDebited(address indexed vault, uint256 amount, uint256 newTrackedAum);
    event RankMarkedDirty(address indexed vault);
    event BucketChanged(address indexed vault, uint256 previous, uint256 current);
    event Slashed(address indexed vault, uint256 failedAmount, uint256 slashed, uint256 newBond);
    /// @notice A pro-rata allocation-loss slash (`slashOnLoss`), distinct from
    ///         the redemption-incident `slash`.
    event SlashedOnLoss(address indexed vault, uint256 lossRatioWad, uint256 slashed, uint256 newBond);
    /// @notice The served-asset denom used to attribute slash revenue changed.
    event ServedAssetDenomSet(bytes32 denom);
    event PointsSystemSet(address pointsSystem);
    event FactoryApproved(address factory);
    event PaymentRevenueUnattributed(address indexed vault, uint256 amount);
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
    function initialize(
        address revenueDistributor_,
        address vaultFactory_,
        address redemptionEngine_,
        address curatorAllocator_
    ) external onlyOwner {
        if (_initialized) revert AlreadyInitialized();
        if (revenueDistributor_ == address(0) || vaultFactory_ == address(0) || curatorAllocator_ == address(0)) {
            revert ZeroAddress();
        }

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
    /// @notice Owner wires the PointsSystem address (SET-ONCE, house sink
    ///         pattern). Launch wiring only.
    function setPointsSystem(address pointsSystem_) external onlyOwner {
        if (pointsSystem != address(0)) revert AlreadyInitialized();
        if (pointsSystem_ == address(0)) revert ZeroAddress();
        pointsSystem = pointsSystem_;
        emit PointsSystemSet(pointsSystem_);
    }

    function setIncentivesEnabled(address vault, bool enabled) external onlyOwner {
        if (!isListed[vault]) revert NotListedError(vault);
        incentivesEnabled[vault] = enabled;
        emit IncentivesEnabled(vault, enabled);
    }

    function setServedAssetDenom(bytes32 denom) external onlyOwner {
        servedAssetDenom = denom;
        emit ServedAssetDenomSet(denom);
    }

    /// @notice Approve an additional template factory for `list()` (S5
    ///         multi-factory). Launch-window wiring, mirroring
    ///         `setPointsSystem`: `onlyOwner`, add-only (no removal), bounded
    ///         so `list()`'s recognition walk stays O(few). Post-renounce the
    ///         factory set is frozen — intended (house renounce-freezes
    ///         semantics).
    function addFactory(address factory_) external onlyOwner {
        if (factory_ == address(0)) revert ZeroAddress();
        if (approvedFactory[factory_] || factory_ == vaultFactory) {
            revert FactoryAlreadyApproved(factory_);
        }
        if (extraFactories.length >= MAX_EXTRA_FACTORIES) revert TooManyFactories();
        approvedFactory[factory_] = true;
        extraFactories.push(factory_);
        emit FactoryApproved(factory_);
    }

    function extraFactoriesLength() external view returns (uint256) {
        return extraFactories.length;
    }

    // =================================================================
    // Listing + bond
    // =================================================================

    /// @dev A vault is listable when the primary `vaultFactory` OR any
    ///      approved extra factory (S5 multi-factory) recognizes it. Bounded
    ///      walk (`MAX_EXTRA_FACTORIES`).
    function _factoryRecognized(address vault) internal view returns (bool) {
        if (IFactoryView(vaultFactory).isFactoryVault(vault)) return true;
        uint256 n = extraFactories.length;
        for (uint256 i = 0; i < n; i++) {
            if (IFactoryView(extraFactories[i]).isFactoryVault(vault)) return true;
        }
        return false;
    }

    /// @inheritdoc ICuratorRegistry
    /// @dev Permissionless, but `vault` must be a factory-recognized instance
    ///      and not already listed. Grants the bond-free base cap and starts
    ///      the reputation clock.
    function list(address vault) external whenInitialized nonReentrant {
        if (!_factoryRecognized(vault)) revert NotFactoryVault(vault);
        if (isListed[vault]) revert AlreadyListed(vault);

        isListed[vault] = true;
        lastRampReset[vault] = uint64(block.timestamp);
        lastAllowanceCheckpoint[vault] = uint64(block.timestamp);
        allVaults.push(vault);

        // Classify redemption exposure ONCE at listing (HP-35): CDT-denominated
        // vaults are excluded from SETTING the avoidance rate.
        redemptionExposed[vault] = _isRedemptionExposed(vault);

        // A fresh vault has no declared APR ⇒ bucket 0.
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
        uint256 requiredBond = u.newCap <= BASE_CAP
            ? 0
            : MembraneMath.mulRatio(u.newCap - BASE_CAP, curve, MembraneConstants.DECIMAL_FRACTIONAL);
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
        uint256 drop = MembraneMath.mulRatio(
            BOND_CURVE_START_WAD - BOND_CURVE_FLOOR_WAD, ramp, MembraneConstants.DECIMAL_FRACTIONAL
        );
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

    /// @notice Compatibility for the primary factory's CuratorVault template.
    /// @dev The vault transferred CDT to revenueDistributor immediately before
    ///      this call. Keep its transfer ownership separate from the atomic
    ///      settlePayment boundary; the pooled templates have no protocol fee
    ///      leg. Never pull or attribute the same payment twice (owner-approved
    ///      single-CuratorVault integration, 2026-09-08). Payments accumulate
    ///      for lifetime observability only; declared APR remains the sole
    ///      ranking and avoidance key.
    function recordPayment(address vault, uint256 cdtAmount) external {
        if (msg.sender != vault || !isListed[vault]) revert NotVault(msg.sender, vault);
        if (!IFactoryView(vaultFactory).isFactoryVault(vault)) revert NotFactoryVault(vault);
        if (cdtAmount == 0) revert ZeroAmount();
        _attributePayment(vault, cdtAmount);
        _recordPayment(vault, cdtAmount);
    }

    /// @inheritdoc ICuratorRegistry
    /// @dev Owner ruling 2026-08-19: "recordPayment can not be self-reported,
    ///      it should be reported automatically as revenue gets distributed."
    ///      This is the replacement: the registry PULLS the CDT from the
    ///      calling vault straight to the RevenueDistributor and records
    ///      exactly what moved — the transfer and cumulative payment entry are one
    ///      atomic action, so a vault can no longer claim a payment it did
    ///      not make. The primary factory retains its immutable legacy
    ///      transfer-then-record path; extra templates cannot call that path.
    ///      Attribution mirrors `slash`: recorded as revenue under
    ///      `servedAssetDenom` when configured (closing the previously
    ///      unattributed-settlement gap), emitted as unattributed otherwise.
    ///      Auth: any listed vault; the vault must have approved the
    ///      registry for `cdtAmount` beforehand.
    function settlePayment(uint256 cdtAmount) external {
        address vault = msg.sender;
        if (!isListed[vault]) revert NotVault(vault, vault);
        if (cdtAmount == 0) revert ZeroAmount();

        cdt.safeTransferFrom(vault, revenueDistributor, cdtAmount);
        _attributePayment(vault, cdtAmount);
        _recordPayment(vault, cdtAmount);
    }

    /// @dev Attribute CDT that already sits at the RevenueDistributor. The
    ///      caller owns transfer semantics: `recordPayment` follows the primary
    ///      vault's push, while `settlePayment` performs its pull first.
    function _attributePayment(address vault, uint256 cdtAmount) internal {
        bytes32 denom = servedAssetDenom;
        if (denom != bytes32(0)) {
            IRevDistRevenueRouter(revenueDistributor).recordRevenue(denom, cdtAmount);
        } else {
            emit PaymentRevenueUnattributed(vault, cdtAmount);
        }
    }

    /// @dev Lifetime-observability write shared by atomic `settlePayment` and
    ///      the primary-factory compatibility `recordPayment` path. Saturates
    ///      instead of wrapping; it never changes declared-rate ordering.
    function _recordPayment(address vault, uint256 cdtAmount) internal {
        uint256 cumulative = totalPayments[vault];
        totalPayments[vault] = cdtAmount > type(uint256).max - cumulative ? type(uint256).max : cumulative + cdtAmount;
        emit PaymentRecorded(vault, cdtAmount, totalPayments[vault]);
    }

    /// @notice Credit allocator-measured principal to a listed vault's AUM.
    /// @dev The write is capped by the vault's live bond-backed AUM capacity.
    function creditAum(address vault, uint256 amount) external {
        if (msg.sender != curatorAllocator) revert NotCuratorAllocator(msg.sender);
        if (!isListed[vault]) revert NotListedError(vault);
        if (amount == 0) revert ZeroAmount();
        _checkpointAprAllowance(vault);
        uint256 next = trackedAum[vault] + amount;
        uint256 cap = aumCap(vault);
        if (next > cap) revert AumExceedsCap(next, cap);
        trackedInflow[vault] += amount;
        _writeTrackedAum(vault, next);
        emit AumCredited(vault, amount, next);
    }

    function debitAum(address vault, uint256 amount) external {
        if (msg.sender != curatorAllocator) revert NotCuratorAllocator(msg.sender);
        if (!isListed[vault]) revert NotListedError(vault);
        if (amount == 0) revert ZeroAmount();
        _checkpointAprAllowance(vault);
        uint256 current = trackedAum[vault];
        uint256 applied = amount > current ? current : amount;
        trackedOutflow[vault] += applied;
        uint256 next = current - applied;
        if (redemptionExposed[vault]) {
            _totalExposedAum = _totalExposedAum - current + next;
        }
        trackedAum[vault] = next;
        rankDirty[vault] = true;
        emit RankMarkedDirty(vault);
        emit AumDebited(vault, applied, next);
    }

    /// @inheritdoc ICuratorRegistry
    /// @dev Auth: the vault itself. The declared APR is the canonical ranking
    ///      key. Gated 7 days; no rate bound is imposed.
    function declareRate(address vault, uint256 rateWad) external {
        if (msg.sender != vault || !isListed[vault]) revert NotVault(msg.sender, vault);
        uint64 last = lastDeclareTime[vault];
        if (last != 0 && block.timestamp < last + DECLARE_GATE_S) {
            revert DeclareGateActive(last + uint64(DECLARE_GATE_S));
        }
        _checkpointAprAllowance(vault);
        declaredRate[vault] = rateWad;
        lastDeclareTime[vault] = uint64(block.timestamp);
        _recomputeBucket(vault);
        emit RateDeclared(vault, rateWad);
    }

    /// @inheritdoc ICuratorRegistry
    /// @dev The tracked principal used for APR allowance accrual and redemption
    ///      weighting. Ranking itself is keyed only by `declaredRate`.
    function rateDenominator(address vault) public view returns (uint256) {
        return trackedAum[vault];
    }

    function realizedRate(address vault) public view returns (uint256) {
        return declaredRate[vault];
    }

    /// @inheritdoc ICuratorRegistry
    /// @dev Clamped to `MAX_BUCKET_INDEX`: the index bounds every bucket walk
    ///      via `_maxSeenBucket`, so it must not scale with `realizedRate`
    ///      (a dust-AUM vault can push the raw rate near 1e42 — Bug08).
    function bucketOf(address vault) public view returns (uint256) {
        uint256 index = declaredRate[vault] / BUCKET_WIDTH_WAD;
        return index > MAX_BUCKET_INDEX ? MAX_BUCKET_INDEX : index;
    }

    /// @inheritdoc ICuratorRegistry
    /// @dev Reads the settled declared-rate bucket assignment (HP-38c).
    function bucketMembers(uint256 index) external view returns (address[] memory vaults, uint256[] memory aums) {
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
    ///         lowest declared-APR vaults redeemed first). O(1) hint.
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

    /// @notice Permissionless refresh of a vault's settled bucket assignment.
    ///         AUM debits mark the rank dirty because discovery weights changed;
    ///         this call refreshes discovery even though the declared-rate key
    ///         itself is unchanged.
    function pokeRank(address vault) external {
        if (!isListed[vault]) revert NotListedError(vault);
        rankDirty[vault] = false;
        _recomputeBucket(vault);
    }

    function checkpointAprAllowance(address vault) external returns (uint256) {
        if (!isListed[vault]) revert NotListedError(vault);
        _checkpointAprAllowance(vault);
        return accruedAprAllowance[vault];
    }

    /// @inheritdoc ICuratorRegistry
    /// @dev Settlement checkpoints first, then consumes the full protocol leg
    ///      when that gain is recognized. A later liquidity shortfall becomes
    ///      `owedProtocol`; it must not leave the same allowance spendable
    ///      again. The carried division remainder is intentionally untouched.
    function consumeAprAllowance(address vault, uint256 amount) external returns (uint256 remaining) {
        if (msg.sender != vault || !isListed[vault]) revert NotVault(msg.sender, vault);
        if (amount == 0) revert ZeroAmount();
        uint256 available = accruedAprAllowance[vault];
        if (amount > available) revert InsufficientAprAllowance(available, amount);
        remaining = available - amount;
        accruedAprAllowance[vault] = remaining;
        emit AprAllowanceConsumed(vault, amount, remaining);
    }

    /// @inheritdoc ICuratorRegistry
    function aprAllowance(address vault) external view returns (uint256 allowance) {
        (allowance,) = _previewAprAllowance(vault, uint64(block.timestamp));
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

        // A redemption-incident slash is a forfeiture SIGNAL: forfeit the
        // curator's unvested RiskManager points (L2). A redemption failure is
        // misconduct, not a measured principal loss, so the L3 loss score is
        // fed lossRatio 0 (pure forfeiture, per PointsSystem's slash-signal
        // contract). Best-effort: the points hook must never brick a slash.
        _reportLossToPoints(vault, 0);

        _assertVaultBounds(vault);
        emit Slashed(vault, failedAmount, slashed, bondOf[vault]);
        _checkInvariants();
    }

    /// @inheritdoc ICuratorRegistry
    /// @dev The S3 allocation-loss bridge (owner ruling 2026-08-26): the
    ///      listed vault reports a realized settle-loss and its bond is slashed
    ///      PRO-RATA to `lossRatioWad`, so bonded capital bleeds on allocation
    ///      losses as an independent backstop. Permissionless bond is excluded
    ///      from curator skin until its economic owner can be attributed.
    ///      Slashed CDT follows the
    ///      same RevenueDistributor path as `slash`; the reputation clock
    ///      resets. Does NOT itself call `points.reportCuratorLoss`: the vault
    ///      reports its own curator's loss in the same tx (auth as a listed
    ///      vault), so re-reporting here would double-forfeit.
    function slashOnLoss(address vault, uint256 lossRatioWad) external nonReentrant returns (uint256 slashed) {
        if (msg.sender != vault) revert NotVault(msg.sender, vault);
        if (!isListed[vault]) revert NotListedError(vault);

        uint256 bond = bondOf[vault];
        uint256 ratio =
            lossRatioWad > MembraneConstants.DECIMAL_FRACTIONAL ? MembraneConstants.DECIMAL_FRACTIONAL : lossRatioWad;
        slashed = MembraneMath.mulRatio(bond, ratio, MembraneConstants.DECIMAL_FRACTIONAL);

        _applyAllocationLossSlash(vault, lossRatioWad, slashed, bond);
    }

    /// @inheritdoc ICuratorRegistry
    function slashAmountOnLoss(address vault, uint256 amount, uint256 lossRatioWad)
        external
        nonReentrant
        returns (uint256 slashed)
    {
        if (msg.sender != vault) revert NotVault(msg.sender, vault);
        if (!isListed[vault]) revert NotListedError(vault);

        uint256 bond = bondOf[vault];
        slashed = amount < bond ? amount : bond;
        _applyAllocationLossSlash(vault, lossRatioWad, slashed, bond);
    }

    function _applyAllocationLossSlash(address vault, uint256 lossRatioWad, uint256 slashed, uint256 bond) private {
        if (slashed > 0) {
            bondOf[vault] = bond - slashed;
            totalBonded -= slashed;
            cdt.safeTransfer(revenueDistributor, slashed);
            bytes32 denom = servedAssetDenom;
            if (denom != bytes32(0)) {
                IRevDistRevenueRouter(revenueDistributor).recordRevenue(denom, slashed);
            } else {
                emit SlashRevenueUnattributed(vault, slashed);
            }
        }

        // Any slash resets the reputation clock (HP-29).
        lastRampReset[vault] = uint64(block.timestamp);

        _assertVaultBounds(vault);
        emit SlashedOnLoss(vault, lossRatioWad, slashed, bondOf[vault]);
        _checkInvariants();
    }

    /// @dev Best-effort points loss report used by the redemption-incident slash. Resolves
    ///      the vault's curator (defensive probe) and calls
    ///      `points.reportCuratorLoss`; never reverts the slash on failure.
    function _reportLossToPoints(address vault, uint256 lossRatioWad) internal {
        address ps = pointsSystem;
        if (ps.code.length == 0) return;
        // Codeless-vault guard: try/catch does NOT catch the caller-side
        // extcodesize check, which would revert the slash itself. Same
        // defensive pattern as `_isRedemptionExposed`.
        if (vault.code.length == 0) return;
        try IVaultCurator(vault).curator() returns (address c) {
            if (c != address(0)) {
                try IPointsLossReport(ps).reportCuratorLoss(c, lossRatioWad) {} catch {}
            }
            try IVaultCurator(vault).curatorAffiliate() returns (address affiliate) {
                if (affiliate != address(0) && affiliate != c) {
                    try IPointsLossReport(ps).reportCuratorLoss(affiliate, lossRatioWad) {} catch {}
                }
            } catch {}
        } catch {}
    }

    // =================================================================
    // Views
    // =================================================================

    function allVaultsLength() external view returns (uint256) {
        return allVaults.length;
    }

    function _writeTrackedAum(address vault, uint256 next) internal {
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
        rankDirty[vault] = false;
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
            // A declaration can move within a bucket, so restore exact
            // `(declaredRate,address)` order before refreshing discovery.
            _bucketRemove(previous, vault);
            _bucketAdd(target, vault);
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
        address[] storage members = _bucketList[index];
        uint256 n = members.length;
        members.push(vault);
        uint256 insert = n;
        uint256 rate = declaredRate[vault];
        while (insert > 0) {
            address prior = members[insert - 1];
            uint256 priorRate = declaredRate[prior];
            if (priorRate < rate || (priorRate == rate && prior < vault)) break;
            members[insert] = prior;
            _bucketPos[index][prior] = insert + 1;
            insert--;
        }
        members[insert] = vault;
        _bucketPos[index][vault] = insert + 1;
        // Hint maintenance (O(1)): a fresh member can only LOWER the minimum.
        if (index < _minNonEmptyBucket) _minNonEmptyBucket = index;
        if (index > _maxSeenBucket) _maxSeenBucket = index;
    }

    function _bucketRemove(uint256 index, address vault) internal {
        uint256 pos = _bucketPos[index][vault];
        if (pos == 0) return;
        address[] storage members = _bucketList[index];
        uint256 lastPos = members.length;
        for (uint256 i = pos; i < lastPos; i++) {
            address moved = members[i];
            members[i - 1] = moved;
            _bucketPos[index][moved] = i;
        }
        members.pop();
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

    /// @dev Exact AUM-weighted mean over the cheapest 9% of exposed depth.
    ///      Members are deterministic within each bucket by `(rate,address)`;
    ///      the boundary member contributes only the amount needed to reach 9%.
    function _refreshAvoidanceRate() internal {
        uint256 lo = _minNonEmptyBucket;
        if (lo == NO_BUCKET) return; // no bucket populated ⇒ hold-last
        uint256 hi = _maxSeenBucket;
        uint256 target = Math.mulDiv(_totalExposedAum, DISCOVERY_DEPTH_BPS, 10_000);
        if (target == 0) return;
        uint256 weighted;
        uint256 weightedRemainder;
        uint256 filled;
        for (uint256 b = lo; b <= hi && filled < target; b++) {
            address[] storage members = _bucketList[b];
            uint256 n = members.length;
            for (uint256 i = 0; i < n && filled < target; i++) {
                address v = members[i];
                if (!redemptionExposed[v]) continue; // HP-35: CDT vaults excluded
                uint256 aum = trackedAum[v];
                if (aum == 0) continue;
                uint256 take = aum < target - filled ? aum : target - filled;
                uint256 rate = declaredRate[v];
                weighted += Math.mulDiv(rate, take, target);
                uint256 termRemainder = mulmod(rate, take, target);
                if (termRemainder != 0 && weightedRemainder >= target - termRemainder) {
                    weighted++;
                    weightedRemainder -= target - termRemainder;
                } else {
                    weightedRemainder += termRemainder;
                }
                filled += take;
            }
        }
        if (filled == target) _lastAvoidanceRate = weighted;
    }

    function _checkpointAprAllowance(address vault) internal {
        uint64 now64 = uint64(block.timestamp);
        (uint256 allowance, uint256 remainder) = _previewAprAllowance(vault, now64);
        lastAllowanceCheckpoint[vault] = now64;
        accruedAprAllowance[vault] = allowance;
        aprAllowanceRemainder[vault] = remainder;
    }

    function _previewAprAllowance(address vault, uint64 now64)
        internal
        view
        returns (uint256 allowance, uint256 remainder)
    {
        allowance = accruedAprAllowance[vault];
        remainder = aprAllowanceRemainder[vault];
        uint64 last = lastAllowanceCheckpoint[vault];
        if (allowance == type(uint256).max) return (allowance, 0);
        if (last == 0 || now64 == last) return (allowance, remainder);
        uint256 rate = declaredRate[vault];
        uint256 aum = trackedAum[vault];
        if (rate == 0 || aum == 0) return (allowance, remainder);

        uint256 high;
        assembly ("memory-safe") {
            let mm := mulmod(rate, aum, not(0))
            let low := mul(rate, aum)
            high := sub(sub(mm, low), lt(mm, low))
        }
        if (high >= APR_ALLOWANCE_DENOMINATOR) {
            return (type(uint256).max, 0);
        }
        uint256 q = Math.mulDiv(rate, aum, APR_ALLOWANCE_DENOMINATOR);
        uint256 r = mulmod(rate, aum, APR_ALLOWANCE_DENOMINATOR);
        uint256 dt = uint256(now64 - last);
        if (q != 0 && dt > (type(uint256).max - allowance) / q) {
            return (type(uint256).max, 0);
        }
        uint256 remainderTotal = r * dt + remainder;
        uint256 integerAdd = q * dt;
        uint256 fractionalAdd = remainderTotal / APR_ALLOWANCE_DENOMINATOR;
        uint256 room = type(uint256).max - allowance;
        if (integerAdd > room || fractionalAdd > room - integerAdd) {
            return (type(uint256).max, 0);
        } else {
            allowance += integerAdd + fractionalAdd;
            remainder = remainderTotal % APR_ALLOWANCE_DENOMINATOR;
        }
    }

    /// @dev Redemption-exposure probe (HP-35). A CuratorVault answers `asset()`;
    ///      asset()==cdt ⇒ CDT-denominated (NOT exposed). No `asset()` signal
    ///      (non-4626 address, e.g. a bare test address) defaults to EXPOSED —
    ///      safe because production listings are factory-gated to real vaults.
    function _isRedemptionExposed(address vault) internal view returns (bool) {
        if (vault.code.length == 0) return true; // no code ⇒ default exposed
        // Optional template self-classification first (S5): an audited
        // non-USD template (MBRN-denominated DiscoVault) opts out of the
        // engine walk it structurally cannot serve.
        try IVaultRedemptionCapable(vault).redemptionCapable() returns (bool capable) {
            return capable;
        } catch {}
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
