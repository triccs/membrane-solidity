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
import {ICuratorBondEscrow} from "./interfaces/ICuratorBondEscrow.sol";
import {CuratorRateIndex} from "./CuratorRateIndex.sol";
import {CuratorRegistryRateFacet} from "./CuratorRegistryRateFacet.sol";
import {CuratorPhiFacet} from "./CuratorPhiFacet.sol";
import {CuratorPhiStorage} from "./lib/CuratorPhiStorage.sol";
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

interface IPrimaryCuratorCarryView {
    function isCuratorVault(address vault) external view returns (bool);
    function carryLedgerOf(address vault) external view returns (address);
}

interface ICuratorVaultFactoryAdmissionView {
    function isOwnerlessCuratorVault(address vault) external view returns (bool);
}

interface ICuratorVaultFactoryBondView {
    function bondEscrowOf(address vault) external view returns (address);
}

interface ITransmuterPairedAssetView {
    function pairedAsset() external view returns (address);
}

interface ICuratorVaultCanonicalWiringView {
    function registry() external view returns (address);
    function drawTracker() external view returns (address);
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
///         bonds + AUM caps, observed-funded/phi redemption ranking, segmented
///         APR obligations, and bond loss coverage. PORT-ONLY — no Rust analogue.
///
///         Design anchors (stable IDs; economics fixed by the memo — not
///         re-derived here):
///         - HP-7/37c:  bond scales capacity. Bond-free base cap = 100_000e18
///           CDT-value; above it, `aumCap = BASE_CAP + bonded × 1e18 /
///           bondCurve(ramp)`, where `bondCurve` decays LINEARLY 20% → 5% over
///           90 days of clean record. Any slash resets the ramp clock.
///         - HP-5: ordinary ranking uses authenticated observed-funded yield;
///           an active phi incident supplies the effective rank. Fixed 0.1%-
///           point bands use swap-pop membership with no within-band ordering.
///         - HP-8: realized allocation losses slash attributed bond pro rata,
///           or by an exact vault-reported amount capped at the bonded balance.
///           Slashed CDT routes through the RevenueDistributor.
///         - HP-25: redemption weight is live Transmuter exposure in effective-
///           rate bands; matured exposure supplies separate avoidance depth.
///         - HP-27: bond exit = declared-cap winddown + a fourteen-day delay;
///           the bond is only releasable once allocator-tracked AUM sits at or
///           below the declared cap.
///
///         ADMIN SURFACE (specs/CAPITAL_LOSS_SURFACE.md HP-A1..A3): the bond-
///         loss entrypoints and every bond-curve parameter (base cap, curve
///         start/floor, ramp length) have NO owner-configurable setters in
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
    uint256 public constant WINDDOWN_DELAY_S = 14 days;

    /// @notice Declared-% change gate (HP-5).
    uint256 public constant DECLARE_GATE_S = 7 days;

    /// @notice Compatibility getter for the rate satellite's exact 0.1%-point bands.
    uint256 public constant BUCKET_WIDTH_WAD = 1e15;

    /// @notice Compatibility getter for the satellite's 1000% terminal band.
    uint256 public constant MAX_BUCKET_INDEX = 10_000;

    uint256 public constant MAX_REDEMPTION_SLICE = 32;
    uint256 internal constant CURATOR_PROBE_GAS = 20_000;
    uint256 internal constant BOND_VIEW_GAS = 30_000;
    uint256 internal constant POINTS_REPORT_GAS = 80_000;

    /// @notice Avoidance-rate genesis seed (HP-35 / §A11 pin): 1% in WAD
    ///         (DECIMAL_FRACTIONAL/yr, same units as `ratesConfig.baseInterestRate`).
    ///         Seeded ONCE in `initialize`; thereafter the avoidance rate is
    ///         discovered from the cheapest 9% of carry-ledger-matured eligible
    ///         Transmuter exposure or held last when discovery depth is empty.
    uint256 public constant GENESIS_AVOIDANCE_RATE_WAD = 1e16;

    /// @notice Bound on the approved extra-factory set (S5 multi-factory) —
    ///         `list()` walks it once per listing.
    uint256 public constant MAX_EXTRA_FACTORIES = 8;

    /// @notice Compatibility getter for the satellite's cheapest-depth slice.
    uint256 public constant DISCOVERY_DEPTH_BPS = 900;

    // -----------------------------------------------------------------
    // Immutable wiring
    // -----------------------------------------------------------------

    /// @notice The CDT ERC20 — bonds are pulled and slashed in this token.
    IERC20 public immutable cdt;
    /// @notice Dedicated implementation for the delegatecalled phi state machine.
    CuratorPhiFacet private immutable _curatorPhiFacet;
    /// @notice Immutable 0.1%-band observed-rate, redemption, and avoidance index.
    CuratorRateIndex private immutable _rateIndex;
    CuratorRegistryRateFacet private immutable _rateFacet;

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

    /// @notice Canonical Transmuter — the sole writer of live lender-facing
    ///         redemption exposure. SET-ONCE during launch wiring.
    address public transmuter;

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
    /// @notice Primary CuratorVault-factory instances allowed to submit
    ///         RiskManager points. This is set automatically on permissionless
    ///         listing; pooled families admitted through extra factories stay
    ///         outside this incentive model.
    mapping(address => bool) public incentivesEnabled;
    /// @notice Segregated bond CDT per vault (own accounting; non-yielding;
    ///         never counted as anything else).
    mapping(address => uint256) public bondOf;
    /// @notice Sum of all live bonds == the CDT the contract holds for bonds.
    uint256 public totalBonded;

    /// @notice Timestamp of the last ramp reset = listing OR last slash
    ///         ("lastSlashOrListing"). Zero ⇒ not listed.
    mapping(address => uint64) public lastRampReset;

    /// @notice Declared APR obligation/cap (WAD) plus its policy timestamp.
    ///         Ordinary redemption rank comes from authenticated observed yield.
    mapping(address => uint256) public declaredRate;
    mapping(address => uint64) public lastDeclareTime;
    mapping(address => uint256) public accruedAprAllowance;
    mapping(address => uint256) public aprAllowanceRemainder;
    mapping(address => uint64) public lastAllowanceCheckpoint;
    /// @notice Lifetime CDT actually delivered by each vault. Observability
    ///         only; it cannot change observed rank or avoidance discovery.
    mapping(address => uint256) public totalPayments;

    /// @notice Allocator-routed principal (CDT-value WAD), written only by the wired
    ///         CuratorAllocator. It is the APR-obligation denominator; live
    ///         Transmuter exposure independently supplies redemption weight.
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

    /// @notice Enumerable listing (bounded by the factory-vault count).
    address[] public allVaults;

    // -----------------------------------------------------------------
    // Avoidance rate (IAvoidanceRateSource, HP-35 / HP-35b)
    // -----------------------------------------------------------------

    /// @notice Last discovered avoidance rate (WAD, DECIMAL_FRACTIONAL/yr).
    ///         Seeded to GENESIS_AVOIDANCE_RATE_WAD in `initialize`; complete
    ///         publications with nonzero selected depth refresh it, otherwise it
    ///         holds last. A stored read cannot revert because Cdp's wired rate
    ///         seam hard-reverts when its source reverts (Cdp.sol:5196-5212).
    uint256 private _lastAvoidanceRate;

    /// @notice Q58-B: false until the first complete publication with nonzero
    ///         selected depth replaces the genesis seed. Read by Cdp to anchor
    ///         its adaptive rate on the first discovered value.
    bool public override avoidanceRateDiscovered;

    /// @notice Redemption-exposure classification captured at `list()`
    ///         (HP-35): true ⇒ the vault participates in avoidance-rate
    ///         discovery; false ⇒ CDT-denominated (asset()==cdt), excluded
    ///         from SETTING the rate. Bucket membership is unaffected — only
    ///         the avoidance computation filters on this flag.
    mapping(address => bool) public redemptionExposed;
    /// @dev Primary paired CuratorVault classification fixed at listing.
    mapping(address => bool) private _phiVault;

    /// @notice Authenticated live Transmuter exposure used exclusively for
    ///         immediate lender-redemption membership and weight. This is
    ///         distinct from `redemptionExposed`, the static capability flag.
    mapping(address => uint256) public redemptionExposure;

    // -----------------------------------------------------------------
    // Errors
    // -----------------------------------------------------------------

    error NotFactoryVault(address vault);
    error InvalidVaultWiring(address vault);
    error MissingCuratorCarryLedger(address vault);
    error NotPrimaryCuratorVault(address vault);
    error InvalidBondEscrow(address vault);
    error BondEscrowReadFailed();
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
    error NotTransmuter(address caller);
    error NotCuratorAllocator(address caller);
    error NotActiveCurator(address caller, address vault, address curator);
    error InsufficientAprAllowance(uint256 available, uint256 requested);
    error InsufficientPairedBond(address vault, uint256 bonded, uint256 required);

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
    /// @notice A pro-rata allocation-loss slash (`slashOnLoss`).
    event SlashedOnLoss(address indexed vault, uint256 lossRatioWad, uint256 slashed, uint256 newBond);
    /// @notice The served-asset denom used to attribute slash revenue changed.
    event ServedAssetDenomSet(bytes32 denom);
    event PointsSystemSet(address pointsSystem);
    event TransmuterSet(address indexed transmuter);
    event RedemptionExposureSynced(address indexed vault, uint256 previous, uint256 current);
    event FactoryApproved(address factory);
    event PaymentRevenueUnattributed(address indexed vault, uint256 amount);
    /// @notice An allocation-loss slash could not attribute its CDT because `servedAssetDenom`
    ///         was unset: the CDT was transferred to the RevenueDistributor but
    ///         NOT recorded, so it sits there unattributed until the denom is
    ///         configured (then a permissionless flush can deliver it).
    event SlashRevenueUnattributed(address indexed vault, uint256 slashed);
    event PairedBondDebited(address indexed vault, bytes32 indexed incidentId, uint256 amount, uint256 remainingBond);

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

    modifier onlyTransmuter() {
        if (transmuter == address(0) || msg.sender != transmuter) {
            revert NotTransmuter(msg.sender);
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
        _curatorPhiFacet = new CuratorPhiFacet();
        _rateIndex = new CuratorRateIndex(address(this));
        _rateFacet = new CuratorRegistryRateFacet();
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

    /// @notice Wire the canonical Transmuter once. It is the only authority
    ///         allowed to publish `drawn - retired - redeemed` exposure.
    function setTransmuter(address transmuter_) external onlyOwner {
        if (transmuter_ == address(0)) revert ZeroAddress();
        if (transmuter != address(0)) revert AlreadyInitialized();
        transmuter = transmuter_;
        emit TransmuterSet(transmuter_);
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
        bool primary = IFactoryView(vaultFactory).isFactoryVault(vault);
        if (!primary && !_factoryRecognized(vault)) revert NotFactoryVault(vault);
        bool pairedPhi;
        if (primary) {
            bool curatorVault;
            try ICuratorVaultFactoryAdmissionView(vaultFactory).isOwnerlessCuratorVault(vault) returns (bool yes) {
                curatorVault = yes;
            } catch {}
            if (
                curatorVault
                    && (ICuratorVaultCanonicalWiringView(vault).registry() != address(this)
                        || ICuratorVaultCanonicalWiringView(vault).drawTracker() != transmuter)
            ) revert InvalidVaultWiring(vault);
            if (curatorVault && IVaultAsset(vault).asset() != address(cdt)) {
                _requireCanonicalBondEscrow(vault);
                pairedPhi = true;
            }
        }
        if (isListed[vault]) revert AlreadyListed(vault);

        isListed[vault] = true;
        lastRampReset[vault] = uint64(block.timestamp);
        lastAllowanceCheckpoint[vault] = uint64(block.timestamp);
        allVaults.push(vault);

        // Classify redemption exposure ONCE at listing (HP-35): CDT-denominated
        // vaults are excluded from SETTING the avoidance rate.
        redemptionExposed[vault] = _isRedemptionExposed(vault);
        _phiVault[vault] = pairedPhi;

        // The primary factory is the canonical CuratorVault provenance gate.
        // Any caller may list one of its instances and activation follows
        // automatically. Extra factory families remain listed for shared AUM
        // and discovery plumbing but require their own later incentive model.
        if (primary) {
            incentivesEnabled[vault] = true;
            emit IncentivesEnabled(vault, true);
        }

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

    /// @notice Canonical per-vault paired-asset bond escrow created by the
    ///         primary CuratorVaultFactory. Returns zero for CDT-only vaults.
    function curatorBondEscrow(address vault) public view returns (address escrow) {
        (bool ok, bytes memory ret) = vaultFactory.staticcall{gas: BOND_VIEW_GAS}(
            abi.encodeCall(ICuratorVaultFactoryBondView.bondEscrowOf, (vault))
        );
        if (!ok || ret.length != 32) revert BondEscrowReadFailed();
        escrow = abi.decode(ret, (address));
    }

    /// @notice Strict live read of paired bond accounting. The escrow's
    ///         physical Q balance must cover every credited share claim.
    function pairedBondOf(address vault) public view returns (uint256 bonded) {
        address escrow = curatorBondEscrow(vault);
        if (escrow == address(0)) return 0;
        bonded = _strictUint(escrow, abi.encodeCall(ICuratorBondEscrow.backedBond, ()));
    }

    /// @notice Debit a realized-loss incident from the paired bond and route
    ///         the Q directly into the impaired CuratorVault's backing.
    /// @dev The escrow owns exact-once incident replay protection and the O(1)
    ///      pro-rata share-price loss allocation.
    function debitPairedBondForLoss(address vault, bytes32 incidentId, uint256 amount, uint256 lossRatioWad)
        external
        nonReentrant
        returns (uint256 debited)
    {
        if (msg.sender != vault) revert NotVault(msg.sender, vault);
        if (!isListed[vault]) revert NotListedError(vault);
        address escrow = curatorBondEscrow(vault);
        if (escrow == address(0)) revert InvalidBondEscrow(vault);
        uint256 beforeBond = pairedBondOf(vault);
        debited = ICuratorBondEscrow(escrow).debitForLoss(incidentId, amount);
        uint256 remaining = pairedBondOf(vault);
        if (debited > beforeBond || remaining != beforeBond - debited) revert InvalidBondEscrow(vault);

        lastRampReset[vault] = uint64(block.timestamp);
        emit PairedBondDebited(vault, incidentId, debited, remaining);
        emit SlashedOnLoss(vault, lossRatioWad, debited, remaining);
        _checkInvariants();
    }

    /// @inheritdoc ICuratorRegistry
    /// @dev Auth: the vault itself. Declares a lower AUM cap; the bond becomes
    ///      releasable after `WINDDOWN_DELAY_S` provided allocator-tracked AUM has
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
    ///      allocator-tracked AUM still exceeds the declared cap. Releases the bond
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
    // Payment observability + APR obligation
    // =================================================================

    /// @notice Compatibility for the primary factory's CuratorVault template.
    /// @dev The vault transferred CDT to revenueDistributor immediately before
    ///      this call. Keep its transfer ownership separate from the atomic
    ///      settlePayment boundary; the pooled templates have no protocol fee
    ///      leg. Never pull or attribute the same payment twice (owner-approved
    ///      single-CuratorVault integration, 2026-09-08). Payments accumulate
    ///      for lifetime observability only; authenticated observed/phi rate
    ///      publication remains the sole ranking path.
    function recordPayment(address vault, uint256 cdtAmount) external {
        if (msg.sender != vault || !isListed[vault]) revert NotVault(msg.sender, vault);
        if (!IFactoryView(vaultFactory).isFactoryVault(vault)) revert NotFactoryVault(vault);
        if (cdtAmount == 0) revert ZeroAmount();
        _checkpointPhi(vault);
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

        _checkpointPhi(vault);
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
    ///      instead of wrapping; it never changes observed-rate ordering.
    function _recordPayment(address vault, uint256 cdtAmount) internal {
        uint256 cumulative = totalPayments[vault];
        totalPayments[vault] = cdtAmount > type(uint256).max - cumulative ? type(uint256).max : cumulative + cdtAmount;
        emit PaymentRecorded(vault, cdtAmount, totalPayments[vault]);
    }

    /// @notice Credit allocator-measured principal to a listed vault's AUM.
    /// @dev The write is capped by the vault's live bond-backed AUM capacity
    ///      (`aumCap`), for every vault. A paired vault must also have its
    ///      paired escrow cover the new AUM.
    function creditAum(address vault, uint256 amount) external {
        if (msg.sender != curatorAllocator) revert NotCuratorAllocator(msg.sender);
        if (!isListed[vault]) revert NotListedError(vault);
        if (amount == 0) revert ZeroAmount();
        _checkpointAprAllowance(vault);
        uint256 next = trackedAum[vault] + amount;
        // R59 (owner, 2026-11-13: "the bond should be the same for all
        // vaults"): the CDT registry bond caps EVERY vault. A paired vault
        // used to check only its paired escrow and skip this cap.
        uint256 cap = aumCap(vault);
        if (next > cap) revert AumExceedsCap(next, cap);
        if (_phiVault[vault]) {
            ICuratorBondEscrow(_requireCanonicalBondEscrow(vault)).enforceCoverage(next, redemptionExposure[vault]);
        }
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
        trackedAum[vault] = next;
        rankDirty[vault] = true;
        emit RankMarkedDirty(vault);
        emit AumDebited(vault, applied, next);
    }

    /// @inheritdoc ICuratorRegistry
    /// @dev Every primary CuratorVault uses the facet's asymmetric notice:
    ///      raises mature after seven days; decreases apply immediately, with
    ///      paired vaults additionally respecting an active phi lock. Legacy
    ///      families retain the original seven-day between-declarations gate.
    function declareRate(address vault, uint256 rateWad) external {
        if (msg.sender != vault || !isListed[vault]) revert NotVault(msg.sender, vault);
        if (incentivesEnabled[vault]) {
            // Materialize any matured user-noticed raise before interpreting a
            // later declaration. This also prevents retroactive cancellation.
            _activatePendingRate(vault);
            uint256 current = declaredRate[vault];
            uint8 result = abi.decode(
                _delegate(
                    address(_curatorPhiFacet),
                    abi.encodeCall(CuratorPhiFacet.applyDeclaration, (vault, current, rateWad))
                ),
                (uint8)
            );
            if (result > 1) _syncRateIndex(vault, _primaryCarryLedger(vault));
            if ((result & 1) == 0) return;
        } else {
            uint64 last = lastDeclareTime[vault];
            if (last != 0 && block.timestamp < last + DECLARE_GATE_S) {
                revert DeclareGateActive(last + uint64(DECLARE_GATE_S));
            }
        }
        // Immediate active-rate changes split allowance at this transaction.
        // Staging/replacing/cancelling an unmatured raise returns above and
        // therefore leaves every allowance checkpoint field untouched.
        _checkpointAprAllowance(vault);
        declaredRate[vault] = rateWad;
        lastDeclareTime[vault] = uint64(block.timestamp);
        if (redemptionExposure[vault] != 0 && _phiVault[vault]) {
            _syncRateIndex(vault, _primaryCarryLedger(vault));
        }
        emit RateDeclared(vault, rateWad);
    }

    /// @inheritdoc ICuratorRegistry
    function applyPendingRate(address vault) external returns (bool) {
        return _activatePendingRate(vault);
    }

    /// @inheritdoc ICuratorRegistry
    function pendingRate(address vault) external view returns (uint256 rateWad, uint64 validAt) {
        CuratorPhiStorage.Layout storage state = CuratorPhiStorage.layout();
        return (state.pendingDeclaredRate[vault], state.pendingDeclaredRateValidAt[vault]);
    }

    /// @inheritdoc ICuratorRegistry
    /// @dev The tracked principal used for APR allowance accrual and cap
    ///      enforcement. Authenticated `redemptionExposure` supplies live
    ///      redemption weight and carry-ledger maturity supplies avoidance depth.
    function rateDenominator(address vault) public view returns (uint256) {
        return trackedAum[vault];
    }

    /// @inheritdoc ICuratorRegistry
    /// @dev Compatibility alias for the vault's settled satellite membership.
    function bucketOf(address vault) public view returns (uint256) {
        return _rateIndex.bandOf(vault);
    }

    /// @inheritdoc ICuratorRegistry
    function redemptionBucketOf(address vault) public view returns (uint256) {
        return _rateIndex.bandForRate(effectiveRate(vault));
    }

    /// @inheritdoc ICuratorRegistry
    /// @dev Compatibility page over the satellite. Production callers should
    ///      use `redemptionBucketSlice`, which is cursor-bounded explicitly.
    function bucketMembers(uint256 index) external view returns (address[] memory vaults, uint256[] memory aums) {
        (vaults, aums,) = _rateIndex.bandMembers(index, 0, MAX_REDEMPTION_SLICE);
    }

    /// @inheritdoc ICuratorRegistry
    function redemptionBucketSlice(uint256 index, uint256 start, uint256 limit)
        external
        view
        returns (address[] memory vaults, uint256[] memory aums, uint256 nextIndex)
    {
        if (limit > MAX_REDEMPTION_SLICE) limit = MAX_REDEMPTION_SLICE;
        return _rateIndex.bandMembers(index, start, limit);
    }

    /// @inheritdoc ICuratorRegistry
    function nextRedemptionBucket(uint256 from) external view returns (uint256) {
        return _rateIndex.nextLiveBand(from);
    }

    /// @notice Lowest non-empty bucket index, or `NO_BUCKET` when the queue is
    ///         empty. The RedemptionEngine walks ASCENDING from here (HP-38c:
    ///         lowest effective observed/phi bands redeemed first). O(1) hint.
    function lowestNonEmptyBucket() external view returns (uint256) {
        return _rateIndex.nextLiveBand(0);
    }

    /// @notice Highest bucket index ever populated — the walk's upper bound.
    function highestSeenBucket() external view returns (uint256) {
        return MAX_BUCKET_INDEX;
    }

    /// @notice The `NO_BUCKET` sentinel value, so a walker can detect "empty".
    function noBucketSentinel() external pure returns (uint256) {
        return type(uint256).max;
    }

    function inRedemptionSet(address vault) external view returns (bool) {
        return _rateIndex.inSet(vault);
    }

    function inBucketSet(address vault) external view returns (bool) {
        return _rateIndex.inSet(vault);
    }

    function bucketIndexOf(address vault) external view returns (uint256) {
        return _rateIndex.bandOf(vault);
    }

    function redemptionBucketIndexOf(address vault) external view returns (uint256) {
        return _rateIndex.bandOf(vault);
    }

    function redemptionBucketAum(uint256 index) external view returns (uint256) {
        return _rateIndex.liveBandAum(index);
    }

    /// @inheritdoc IAvoidanceRateSource
    /// @dev Stored read — NEVER reverts (Cdp's seam hard-reverts on a reverting
    ///      source; a view over stored state is the safe shape, HP-35b).
    function avoidanceRate() external view override(ICuratorRegistry, IAvoidanceRateSource) returns (uint256) {
        return _lastAvoidanceRate;
    }

    /// @notice Last authoritative O=1 ordinary rate. B=1 expiry is evaluated
    ///         from the ledger grace boundary; measured K=1 changes only when
    ///         begin/continue publishes a complete refresh. Partial pages never leak.
    /// @dev Publication timing remains available from RateIndex.publishedRateState.
    function ordinaryRate(address vault) public view returns (uint256) {
        return _rateIndex.ordinaryRate(vault);
    }

    /// @notice Raw authenticated venue performance telemetry before O=1 capping.
    function rawVenueRate(address vault) external view returns (uint256) {
        return _rateIndex.rawVenueRate(vault);
    }

    /// @notice Rate used by redemption rank and the ordinary bridge floor.
    /// @dev An active phi override supersedes ordinary observed performance;
    ///      the curator's declaration remains a separate obligation/cap input.
    function effectiveRate(address vault) public view returns (uint256 rate) {
        rate = CuratorPhiStorage.layout().phiRankRate[vault];
        if (rate == 0) rate = _rateIndex.ordinaryRate(vault);
        if (rate == 0 && _phiVault[vault] && !_rateIndex.bootstrapRecorded(vault)) rate = _lastAvoidanceRate;
    }

    /// @inheritdoc ICuratorRegistry
    function recordPhiBreach(address vault, uint256 missedNative)
        external
        onlyRedemptionEngine
        nonReentrant
        returns (bool tripped, uint256 paid, uint256 charge)
    {
        if (!isListed[vault]) revert NotListedError(vault);
        if (!_phiVault[vault]) return (false, 0, 0);

        // A matured owner-noticed raise is active before this incident takes
        // its snapshots. The allowance split remains anchored at `validAt`.
        // P=1: a failed redemption after the original fixed window first
        // releases any non-sticky rank override. The same actual failure may
        // then open and charge a new incident; elapsed time alone never does.
        _checkpointRatePolicy(vault);

        uint256 current = _rateIndex.ordinaryRate(vault);
        uint256 avoidanceSnapshot = _lastAvoidanceRate;
        uint256 declarationFloor = declaredRate[vault];
        if (avoidanceSnapshot > declarationFloor) declarationFloor = avoidanceSnapshot;
        address escrow = _requireCanonicalBondEscrow(vault);
        bytes memory result = _delegate(
            address(_curatorPhiFacet),
            abi.encodeCall(
                CuratorPhiFacet.trip,
                (
                    vault,
                    current,
                    avoidanceSnapshot,
                    declarationFloor,
                    trackedAum[vault],
                    missedNative,
                    escrow,
                    revenueDistributor
                )
            )
        );
        (tripped, paid, charge) = abi.decode(result, (bool, uint256, uint256));
        // Every miss is charged (Q288). Only a rank change moves the declaration.
        if (!tripped) return (false, paid, charge);

        // H=2-fixed never turns a curator's independent upward declaration
        // into a decrease. The phi obligation/rank may ratchet while the
        // declaration remains above it.
        if (declarationFloor > declaredRate[vault]) {
            declaredRate[vault] = declarationFloor;
            lastDeclareTime[vault] = uint64(block.timestamp);
        }
        _syncRateIndex(vault, _primaryCarryLedger(vault));
        emit RateDeclared(vault, declaredRate[vault]);
    }

    /// @notice Permissionlessly apply the default lazy return from an expired
    ///         phi rank override. Only the rank override is released; every
    ///         incident liability and coverage requirement remains live.
    function checkpointPhi(address vault) external returns (bool released) {
        if (!isListed[vault]) revert NotListedError(vault);
        released = _checkpointPhi(vault);
    }

    /// @notice Let the active curator opt into or out of sticky phi ranking.
    ///         Turning sticky mode off also performs the eligible lazy expiry.
    function setPhiSticky(address vault, bool sticky) external returns (bool released) {
        if (!isListed[vault]) revert NotListedError(vault);
        if (!_phiVault[vault]) revert InvalidBondEscrow(vault);
        address active;
        try IVaultCurator(vault).curator() returns (address curator_) {
            active = curator_;
        } catch {
            revert NotActiveCurator(msg.sender, vault, address(0));
        }
        if (msg.sender != active || active == address(0)) {
            revert NotActiveCurator(msg.sender, vault, active);
        }
        released = abi.decode(
            _delegate(address(_curatorPhiFacet), abi.encodeCall(CuratorPhiFacet.setStickyMode, (vault, sticky))), (bool)
        );
        if (released) _syncRateIndex(vault, _primaryCarryLedger(vault));
    }

    function phiSticky(address vault) external view returns (bool) {
        return CuratorPhiStorage.layout().stickyPhiRank[vault];
    }

    function _checkpointPhi(address vault) internal returns (bool released) {
        if (!_phiVault[vault]) return false;
        released = abi.decode(
            _delegate(address(_curatorPhiFacet), abi.encodeCall(CuratorPhiFacet.checkpoint, (vault))), (bool)
        );
        if (released) _syncRateIndex(vault, _primaryCarryLedger(vault));
    }

    function _checkpointRatePolicy(address vault) internal returns (bool) {
        _checkpointAprAllowance(vault);
        return _checkpointPhi(vault);
    }

    /// @inheritdoc ICuratorRegistry
    function repayPhi(address vault, uint256 amount) external nonReentrant returns (uint256 paid, uint256 remaining) {
        if (!isListed[vault]) revert NotListedError(vault);
        if (!_phiVault[vault]) revert InvalidBondEscrow(vault);
        address escrow = _requireCanonicalBondEscrow(vault);
        return abi.decode(
            _delegate(
                address(_curatorPhiFacet),
                abi.encodeCall(CuratorPhiFacet.repay, (vault, amount, escrow, revenueDistributor))
            ),
            (uint256, uint256)
        );
    }

    function phiRankRate(address vault) external view returns (uint256) {
        return CuratorPhiStorage.layout().phiRankRate[vault];
    }

    function phiLockUntil(address vault) external view returns (uint64) {
        return CuratorPhiStorage.layout().phiLockUntil[vault];
    }

    function owedPhi(address vault) external view returns (uint256) {
        return CuratorPhiStorage.layout().owedPhi[vault];
    }

    function declarationVersion(address vault) external view returns (uint256) {
        return CuratorPhiStorage.layout().declarationVersion[vault];
    }

    /// @notice Compatibility alias for the bounded rate/maturity checkpoint.
    function pokeRank(address vault) external {
        if (!isListed[vault]) revert NotListedError(vault);
        _checkpointRatePolicy(vault);
        rankDirty[vault] = false;
        _syncCurrentRateIndex(vault);
    }

    /// @notice Begin a permissionless frozen-upper-bound observed-rate refresh.
    /// @dev Membership is synchronized only from the satellite's stable
    ///      `ordinaryRate`: an unfinished page cannot leak a partial numerator.
    function beginRateRefresh(address vault) external returns (bool finalized) {
        if (!isListed[vault]) revert NotListedError(vault);
        // Freeze the refresh cap only after any matured noticed raise becomes
        // active. A later raise cannot rewrite an in-flight refresh's cap.
        _checkpointRatePolicy(vault);
        address ledger = _primaryCarryLedger(vault);
        (bool done, uint256 next, uint256 selected) = abi.decode(
            _delegate(
                address(_rateFacet),
                abi.encodeCall(
                    CuratorRegistryRateFacet.begin,
                    (
                        address(_rateIndex),
                        vault,
                        ledger,
                        _effectiveObligationRate(vault),
                        CuratorPhiStorage.layout().phiRankRate[vault],
                        redemptionExposure[vault]
                    )
                )
            ),
            (bool, uint256, uint256)
        );
        finalized = done;
        _acceptAvoidance(next, selected);
    }

    /// @notice Consume one bounded page of at most 32 authenticated receipt lots.
    function continueRateRefresh(address vault, uint256 limit) external returns (bool finalized, uint256 nextCursor) {
        if (!isListed[vault]) revert NotListedError(vault);
        // A notice can mature between pages. Materialize its APR policy while
        // leaving the satellite's in-flight obligation cap frozen; the next
        // beginRateRefresh snapshots the newly active declaration.
        _checkpointRatePolicy(vault);
        address ledger = _primaryCarryLedger(vault);
        uint256 next;
        uint256 selected;
        (finalized, nextCursor, next, selected) = abi.decode(
            _delegate(
                address(_rateFacet),
                abi.encodeCall(
                    CuratorRegistryRateFacet.step,
                    (
                        address(_rateIndex),
                        vault,
                        ledger,
                        limit,
                        CuratorPhiStorage.layout().phiRankRate[vault],
                        redemptionExposure[vault]
                    )
                )
            ),
            (bool, uint256, uint256, uint256)
        );
        _acceptAvoidance(next, selected);
    }

    /// @notice Scan-free candidate checkpoint used by redemption before service.
    /// @dev It lazily releases phi, reads the last atomically published ordinary
    ///      authority (including B=1 grace expiry), refreshes maturity and
    ///      reindexes the candidate. It does not advance measured K=1 windows.
    ///      Receipt scans remain exclusively in the permissionless begin/continue
    ///      wrappers; their completed publication is what applies measured K=1
    ///      decay, and an open refresh cannot impose work on a lender exit.
    ///      A changed band is handled by the engine's swap-pop-safe retry.
    function checkpointVaultRate(address vault, uint256) external returns (bool finalized, uint256 nextCursor) {
        if (!isListed[vault]) revert NotListedError(vault);
        bool released = _checkpointRatePolicy(vault);
        rankDirty[vault] = false;
        if (!released) _syncCurrentRateIndex(vault);
        return (true, 0);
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

    /// @inheritdoc ICuratorRegistry
    /// @dev The S3 allocation-loss bridge (owner ruling 2026-08-26): the
    ///      listed vault reports a realized settle-loss and its bond is slashed
    ///      PRO-RATA to `lossRatioWad`, so bonded capital bleeds on allocation
    ///      losses as an independent backstop. Permissionless bond is excluded
    ///      from curator skin until its economic owner can be attributed.
    ///      Slashed CDT follows the
    ///      the RevenueDistributor path; the reputation clock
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
        try IVaultCurator(vault).curator{gas: CURATOR_PROBE_GAS}() returns (address c) {
            if (c != address(0)) {
                try IPointsLossReport(ps).reportCuratorLoss{gas: POINTS_REPORT_GAS}(c, lossRatioWad) {} catch {}
            }
            try IVaultCurator(vault).curatorAffiliate{gas: CURATOR_PROBE_GAS}() returns (address affiliate) {
                if (affiliate != address(0) && affiliate != c) {
                    try IPointsLossReport(ps).reportCuratorLoss{gas: POINTS_REPORT_GAS}(affiliate, lossRatioWad) {}
                        catch {}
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

    function rateIndex() external view returns (address) {
        return address(_rateIndex);
    }

    /// @notice Atomically publish a listed vault's authoritative live
    ///         Transmuter exposure. Only the set-once canonical Transmuter may
    ///         write it; exact AUM mutations never enter this path.
    function syncRedemptionExposure(address vault, uint256 next) external onlyTransmuter {
        if (!isListed[vault]) revert NotListedError(vault);
        uint256 previous = redemptionExposure[vault];
        IPrimaryCuratorCarryView primaryFactory = IPrimaryCuratorCarryView(vaultFactory);
        bool primary = primaryFactory.isCuratorVault(vault);
        address ledger;
        if (primary) {
            ledger = primaryFactory.carryLedgerOf(vault);
            if (ledger == address(0)) revert MissingCuratorCarryLedger(vault);
        }
        (uint256 avoidance, uint256 selected) = abi.decode(
            _delegate(
                address(_rateFacet),
                abi.encodeCall(
                    CuratorRegistryRateFacet.syncExposure,
                    (
                        address(_rateIndex),
                        vault,
                        ledger,
                        previous,
                        next,
                        _lastAvoidanceRate,
                        CuratorPhiStorage.layout().phiRankRate[vault],
                        primary,
                        redemptionExposed[vault]
                    )
                )
            ),
            (uint256, uint256)
        );
        _acceptAvoidance(avoidance, selected);
        redemptionExposure[vault] = next;
        emit RedemptionExposureSynced(vault, previous, next);
    }

    function _writeTrackedAum(address vault, uint256 next) internal {
        trackedAum[vault] = next;
        rankDirty[vault] = false;
    }

    // =================================================================
    // Internals — immutable rate satellite
    // =================================================================

    function _primaryCarryLedger(address vault) internal view returns (address ledger) {
        IPrimaryCuratorCarryView primaryFactory = IPrimaryCuratorCarryView(vaultFactory);
        if (!primaryFactory.isCuratorVault(vault)) revert NotPrimaryCuratorVault(vault);
        ledger = primaryFactory.carryLedgerOf(vault);
        if (ledger == address(0)) revert MissingCuratorCarryLedger(vault);
    }

    function _syncRateIndex(address vault, address ledger) internal {
        _syncRateIndex(vault, ledger, redemptionExposure[vault]);
    }

    function _syncCurrentRateIndex(address vault) internal {
        if (_phiVault[vault]) {
            _syncRateIndex(vault, _primaryCarryLedger(vault));
        } else {
            _rateIndex.syncVault(vault, redemptionExposure[vault], 0, 0);
        }
    }

    function _syncRateIndex(address vault, address ledger, uint256 expectedLive) internal {
        (uint256 next, uint256 selected) = abi.decode(
            _delegate(
                address(_rateFacet),
                abi.encodeCall(
                    CuratorRegistryRateFacet.sync,
                    (address(_rateIndex), vault, ledger, expectedLive, CuratorPhiStorage.layout().phiRankRate[vault])
                )
            ),
            (uint256, uint256)
        );
        _acceptAvoidance(next, selected);
    }

    function _acceptAvoidance(uint256 next, uint256 selected) internal {
        if (selected != 0) {
            _lastAvoidanceRate = next;
            avoidanceRateDiscovered = true; // Q58-B (stored read, never reverts)
        }
    }

    function _effectiveObligationRate(address vault) internal view returns (uint256 cap) {
        cap = declaredRate[vault];
        uint256 phi = CuratorPhiStorage.layout().phiRankRate[vault];
        if (phi > cap) cap = phi;
    }

    function _checkpointAprAllowance(address vault) internal returns (bool activated) {
        uint64 now64 = uint64(block.timestamp);
        (uint256 allowance, uint256 remainder) = _previewAprAllowance(vault, now64);
        lastAllowanceCheckpoint[vault] = now64;
        accruedAprAllowance[vault] = allowance;
        aprAllowanceRemainder[vault] = remainder;

        CuratorPhiStorage.Layout storage state = CuratorPhiStorage.layout();
        uint64 validAt = state.pendingDeclaredRateValidAt[vault];
        if (validAt == 0 || now64 < validAt) return false;
        uint256 nextRate = state.pendingDeclaredRate[vault];
        state.pendingDeclaredRate[vault] = 0;
        state.pendingDeclaredRateValidAt[vault] = 0;
        // Pending is written only for nextRate > active. Every later active
        // increase either consumes it here or phi-reconciles it against the
        // resulting declaration floor, so a matured pending rate is strictly
        // greater than the active rate by construction.
        declaredRate[vault] = nextRate;
        // The economic transition occurred at the promised boundary even if a
        // permissionless caller materializes it later.
        lastDeclareTime[vault] = validAt;
        emit RateDeclared(vault, nextRate);
        return true;
    }

    function _previewAprAllowance(address vault, uint64 now64)
        internal
        view
        returns (uint256 allowance, uint256 remainder)
    {
        CuratorPhiStorage.Layout storage state = CuratorPhiStorage.layout();
        uint64 last = lastAllowanceCheckpoint[vault];
        return _curatorPhiFacet.previewAprAllowance(
            accruedAprAllowance[vault],
            aprAllowanceRemainder[vault],
            declaredRate[vault],
            state.pendingDeclaredRate[vault],
            trackedAum[vault],
            last,
            state.pendingDeclaredRateValidAt[vault],
            now64
        );
    }

    function _activatePendingRate(address vault) internal returns (bool) {
        uint64 validAt = CuratorPhiStorage.layout().pendingDeclaredRateValidAt[vault];
        return validAt != 0 && block.timestamp >= validAt && _checkpointAprAllowance(vault);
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

    function _requireCanonicalBondEscrow(address vault) private view returns (address escrow) {
        address paired = _strictAddress(transmuter, abi.encodeCall(ITransmuterPairedAssetView.pairedAsset, ()));
        if (paired == address(0) || IVaultAsset(vault).asset() != paired) revert InvalidBondEscrow(vault);

        escrow = curatorBondEscrow(vault);
        if (
            escrow.code.length == 0 || _strictAddress(escrow, abi.encodeCall(ICuratorBondEscrow.vault, ())) != vault
                || _strictAddress(escrow, abi.encodeCall(ICuratorBondEscrow.registry, ())) != address(this)
                || _strictAddress(escrow, abi.encodeCall(ICuratorBondEscrow.pairedAsset, ())) != paired
        ) revert InvalidBondEscrow(vault);
        pairedBondOf(vault);
    }

    function _strictAddress(address target, bytes memory callData) private view returns (address value) {
        if (target.code.length == 0) revert BondEscrowReadFailed();
        (bool ok, bytes memory ret) = target.staticcall{gas: BOND_VIEW_GAS}(callData);
        if (!ok || ret.length != 32) revert BondEscrowReadFailed();
        value = abi.decode(ret, (address));
    }

    function _strictUint(address target, bytes memory callData) private view returns (uint256 value) {
        if (target.code.length == 0) revert BondEscrowReadFailed();
        (bool ok, bytes memory ret) = target.staticcall{gas: BOND_VIEW_GAS}(callData);
        if (!ok || ret.length != 32) revert BondEscrowReadFailed();
        value = abi.decode(ret, (uint256));
    }

    function _delegate(address target, bytes memory callData) private returns (bytes memory result) {
        (bool ok, bytes memory returned) = target.delegatecall(callData);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(returned, 32), mload(returned))
            }
        }
        return returned;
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
