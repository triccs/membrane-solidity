// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ICuratorVault} from "../interfaces/ICuratorVault.sol";
import {ICuratorRegistry} from "../interfaces/ICuratorRegistry.sol";
import {ITransmuterDrawTracker} from "../interfaces/ITransmuterDrawTracker.sol";
import {ICarryCoverage} from "../interfaces/ICarryCoverage.sol";
import {IDeployableVenue} from "../interfaces/IDeployableVenue.sol";
import {MembraneConstants} from "../lib/Constants.sol";
import {DecimalNormalizer} from "../lib/DecimalNormalizer.sol";
import {CuratorIncentiveFacet} from "./CuratorIncentiveFacet.sol";
import {CuratorIncentiveStorage as Incentives} from "./CuratorIncentiveStorage.sol";

interface ICuratorAllocatorBurn {
    function onSharesBurned(address user, uint256 shares, uint256 actualValue)
        external
        returns (uint256 principalDebited);
}

interface ICuratorTrackedAumView {
    function trackedAum(address vault) external view returns (uint256);
}

interface ICuratorVaultSatelliteFactoryView {
    function satellitesOf(address vault) external view returns (address bondEscrow, address carryLedger);
    function keeperExecutionReserveLedgerOf(address vault) external view returns (address);
}

/// @dev Minimal seam to the Transmuter's LIVE paired→CDT liquidity bounds,
///      needed by `_liquidCdtBounded` (CS-3, docs/CS3-CONTAINMENT-DESIGN.md
///      §7) so `retrievableCdt` never over-promises the LiquidationEngine on a
///      paired-asset instance. The vault's `drawTracker` address IS the
///      Transmuter (contracts/Transmuter.sol:1555), the same address the
///      `ITransmuteSwap` seam in interfaces/ITransmuteSwap.sol points at; these three views are simply not
///      on `ITransmuterDrawTracker`. Mirrors `DeploymentVaultBase`'s
///      `ITransmuterVaultView` (:23-30) minus `transmute`, which
///      `ITransmuteSwap` already covers.
/// @dev Minimal in-repo CDP surface for the R4 coverage auto-poke. Ported
///      verbatim from `DeploymentVaultBase.sol:42-50` (declaring it locally
///      keeps this file free of a DeploymentVaultBase import). Both members are
///      permissionless on Cdp (`accrue` is `external nonReentrant notFrozen`,
///      Cdp.sol:2359; the stamp is a public mapping getter, Cdp.sol:603).
/// @dev Minimal local seam for the Cdp's LIVE LiquidationEngine wire
///      (`Cdp.sol:426` — `ILiquidationEngine public liquidationEngine`, so the
///      auto-getter is part of the Cdp ABI). OWNER RULING 2026-09-07: the
///      CuratorVault does not STORE an engine address and offers no setter that
///      accepts one; it derives the only address allowed to call
///      `repayUserDebt` from the Cdp it is wired to. Removing the parameter
///      removes the operator-error class outright, which is the right treatment
///      for the single principal-theft primitive in this change.
interface ICdpLiquidationEngine {
    function liquidationEngine() external view returns (address);
}

/// @dev The CuratorAllocator is the reciprocal Cdp wiring authority. The
///      registry exposes the canonical allocator; its SET-ONCE `cdp()` pointer
///      is therefore the permissionless provenance proof for this vault's Cdp
///      wire, without introducing an address allowlist or another admin setter.
interface ICuratorAllocatorCdpView {
    function cdp() external view returns (address);
}

/// @title  CuratorVault
/// @notice ERC-4626 curator vault over protocol venue wrappers (existing
///         DeploymentVault instances), keyed by venue ADDRESS. Reimplements
///         the adopted MetaMorpho shapes (docs/CURATOR-LAYER-MAPPING.md) from
///         their SHAPE descriptions only — no GPL code copied. PORT-ONLY.
///
///         Implements ICuratorVault. Design anchors (honey-pot memo IDs):
///         - HP-11: CDT buffer (instance target fraction), serves CDT-side
///           obligations; redemption output tops it up.
///         - HP-30/34: standardized on-chain profit tracker — realized-gain
///           snapshot (zeroFloorSub), no charge on loss.
///         - HP-38c: settleProtocolPayment is PERMISSIONLESS.
///         - HP-3:  serveRedemption = in-place swap, position not closed.
///
///         Non-transferable shares (house rule, DeploymentVaultBase
///         precedent). Virtual-shares inflation defense via a decimals offset
///         (no dead-deposit bootstrap step). Split-direction rounding: the
///         inherited OZ ERC-4626 conversions round against the caller on every
///         money path (deposit → shares floor, withdraw → shares ceil, etc.).
///
///         CS-3 CONTAINMENT (docs/CS3-CONTAINMENT-DESIGN.md rulings T15/C5):
///         a listed, `redemptionExposed` CuratorVault is the ONLY venue a Cdp
///         position may register for carry coverage, and `Cdp.p.deployedTo[]`
///         is dual-purpose — it is both the coverage set AND the set the
///         LiquidationEngine recalls from. So this contract answers the whole
///         carry surface ported up from `DeploymentVaultBase`: `ICarryCoverage`
///         (`depositPrincipal` + `coverageOf`) and `IDeployableVenue`
///         (`retrievableCdt` + `repayUserDebt`). Shares are already
///         non-transferable, so a share balance IS the segregated per-owner
///         position T15 requires — only the cost basis was missing.
contract CuratorVault is ERC4626, ReentrancyGuardTransient, ICuratorVault, ICarryCoverage, IDeployableVenue {
    using SafeERC20 for IERC20;
    using Math for uint256;

    // =================================================================
    // Constants (port-immutable)
    // =================================================================

    /// @dev Virtual-shares offset (10^OFFSET virtual shares/assets). Factory-
    ///      friendly inflation defense — no per-instance dead-deposit seed.
    uint8 internal constant DECIMALS_OFFSET = 6;

    /// @dev v1 iterable-set bound for BOTH queues (MetaMorpho uses 30; we
    ///      start conservative and re-measure per HP-54).
    uint256 internal constant MAX_QUEUE_LENGTH = 10;

    /// @dev Timelock duration bounds (the instance `timelock` is a
    ///      constructor param clamped to this window).
    uint256 internal constant MIN_TIMELOCK = 1 days;
    uint256 internal constant MAX_TIMELOCK = 2 weeks;

    uint256 internal constant WAD = 1e18;

    /// @dev CS-3: gas cap on every external VIEW probe fired from a recall
    ///      path. Ported from
    ///      `DeploymentVaultBase.EXT_VIEW_GAS`.
    uint256 internal constant EXT_VIEW_GAS = 40_000;
    /// @dev CS-3: gas reserved for our own bookkeeping after the best-effort
    ///      venue gather inside `repayUserDebt`, so the recall always has room
    ///      to burn shares, transfer CDT and re-check the ledgers inside
    ///      `LiquidationEngine.VENUE_CALL_GAS_LIMIT` (1.2m).
    ///
    ///      F2 RE-DERIVATION (2026-09-07). The old flat 150k was ported verbatim
    ///      from `DeploymentVaultBase`, which has exactly ONE venue, and it was
    ///      protecting a tail that walked the `withdrawQueue` TWICE (once to
    ///      price the burn basis after
    ///      `_pullForWithdraw` and the Transmuter conversion had already spent
    ///      most of the frame. `repayUserDebt` now takes ONE `totalAssets()`
    ///      walk at the TOP, before any mutation, and reuses it as both the
    ///      claim basis and the burn basis, so the MANDATORY tail is
    ///      CONSTANT-COST — no queue walk survives in it at any queue length,
    ///      and the reserve is a flat constant again rather than a per-venue
    ///      function:
    ///
    ///          `_burn` (holder balance + totalSupply SSTOREs)           ~10,000
    ///          `cdtBufferLedger` decrement (SSTORE)                      ~5,000
    ///          principal pro-rata debit + `lastSettledAssets` (2 SSTORE) ~12,000
    ///          `cdt.safeTransfer` to the LE (ERC20 transfer)            ~40,000
    ///          `_checkHeldLedgers` (two `balanceOf` staticcalls)        ~10,000
    ///          RecallServed event + frame/branch overhead               ~13,000
    ///                                                                  -------
    ///                                                                   90,000
    ///          margin (x1.33)                                           ~30,000
    ///                                                                  -------
    ///                                                                  120,000
    ///
    ///      The mandatory allocator debit added by HP-A21 is O(1); no registry
    ///      bucket walk or avoidance refresh is reachable from the recall tail.
    ///
    ///      DIRECTION OF ERROR. Too LOW and the tail OOGs, the whole recall
    ///      reverts, and `Cdp.markVenueLiquidationFailed` applies a 12-hour
    ///      operational ban keyed on venue address while retaining the existing
    ///      allocator binding, recall pointer, and 0%-interest coverage. Too
    ///      HIGH and `extRecallPull` gathers less, so the LE
    ///      recovers less THIS round and measures it by balance delta anyway.
    ///      Wildly asymmetric, so the constant errs high.
    uint256 internal constant REPAY_RESERVE_GAS = 120_000;

    /// @dev R4: gas cap on the best-effort `Cdp.accrue` poke fired ahead of a
    ///      user withdraw/redeem. Capped, not uncapped, precisely so the poke
    ///      can NEVER block a withdrawal: an uncapped call that OOGs consumes
    ///      63/64 of the remaining gas and leaves the caller unable to finish
    ///      even though `catch` ran. Sized well above a single-position accrual
    ///      (bounded by MAX_DEPLOYMENT_VENUES_PER_POSITION=3 coverage reads at
    ///      Cdp.VENUE_VIEW_GAS_LIMIT=150k each, plus one Debt write) while
    ///      leaving room for the withdraw itself.

    /// @dev CS-3: gas that must REMAIN before `retrievableCdt` / `coverageOf`
    ///      enter another `withdrawQueue` probe. Below it the walk `break`s and
    ///      the partial sum is returned (see the asymmetry note on
    ///      `retrievableCdt`: under-statement costs recovery, an OOG costs a
    ///      12-hour operational venue ban).
    ///
    ///      SIZING. The expensive unit is one probe, not one loop iteration: a
    ///      queue entry is a DeploymentVault wrapper whose `maxWithdraw` /
    ///      `convertToAssets` cascades into ITS OWN venue view, itself capped at
    ///      `DeploymentVaultBase.EXT_VIEW_GAS` (40k), plus the cold-account and
    ///      `code.length` costs on our side — call it ~50k worst case. The floor
    ///      must also leave room for the `TRANSMUTER_TAIL_GAS_FLOOR` tail that
    ///      may follow the loop, so: 50k probe + 25k tail = 75k. Under the LE's
    ///      150k envelope this yields a partial (conservative) figure instead of
    ///      a ban. Uncapped observers receive the full exact figure.
    uint256 internal constant VENUE_PROBE_GAS_FLOOR = 75_000;

    /// @dev CS-3: gas that must remain before the four Transmuter reads that
    ///      close `_liquidCdtBounded` on a paired-asset instance
    ///      (`cumulativePairedDeposited`, `cumulativePairedSwappedIn`,
    ///      `cdt.balanceOf`, `seniorRefillEscrow` ≈ 20k, plus the mulDiv
    ///      haircut). Below it the function returns `cdtBufferLedger` alone,
    ///      which costs no external call and is a true lower bound on
    ///      deliverable CDT.
    uint256 internal constant TRANSMUTER_TAIL_GAS_FLOOR = 40_000;

    // =================================================================
    // Immutable wiring
    // =================================================================

    /// @notice Protocol CDT token (buffer denomination). Equals `asset()` for
    ///         a CDT-deposit instance.
    IERC20 public immutable cdt;

    /// @notice Economic registry (bond/cap/rank/slash). Immutable.
    ICuratorRegistry public immutable registry;

    /// @notice Per-vault transmuter draw/retire budget seam (HP-23). Used by
    ///         `rebalanceBuffer` on USDC instances. Immutable.
    ITransmuterDrawTracker public immutable drawTracker;

    /// @notice Protocol-payment sink. Payments are settled in CDT here (owner
    ///         ruling 2026-07-21): a non-CDT instance force-converts via the
    ///         public transmute path before hand-off (see
    ///         `settleProtocolPayment`). Immutable.
    address public immutable revenueDistributor;

    /// @notice Instance timelock for venue-cap RAISES. Immutable, clamped to
    ///         [MIN_TIMELOCK, MAX_TIMELOCK].
    uint256 public immutable timelock;

    // =================================================================
    // Role square (owner / curator / allocator / guardian)
    // =================================================================

    address public owner;
    address public curator;
    address public guardian;
    mapping(address => bool) public isAllocator;

    // =================================================================
    // Queues + caps (MetaMorpho shapes over venue addresses)
    // =================================================================

    /// @notice Deposit routing preference (walked head→tail on supply).
    address[] public override supplyQueue;
    /// @notice Canonical position set; `totalAssets` sums over it. Superset
    ///          invariant enforced by `updateWithdrawQueue`.
    address[] public override withdrawQueue;
    /// @notice Per-venue AUM cap, deposit-asset units. 0 ⇒ venue disabled.
    mapping(address => uint256) public override venueCap;

    struct PendingUint192 {
        uint192 value;
        uint64 validAt; // 0 ⇒ no pending change
    }

    /// @notice Pending (timelocked) cap RAISE per venue.
    mapping(address => PendingUint192) public pendingCap;
    /// @dev Membership flag so a venue is added to `withdrawQueue` exactly
    ///      once, on its first nonzero cap.
    mapping(address => bool) internal _inWithdrawQueue;

    // =================================================================
    // Ledgers + profit tracker
    // =================================================================

    /// @notice Idle deposit-asset held by the vault (NEVER `balanceOf` —
    ///         donations stay inert to the exchange rate).
    uint256 public idleLedger;
    /// @notice CDT buffer (HP-11), CDT units. Valued 1:1 in `totalAssets`
    ///         (peg-book convention, matches DeploymentVaultBase).
    uint256 public cdtBufferLedger;

    /// @notice Buffer target as a fraction of totalAssets (WAD). Instance
    ///         parameter (HP-11), priced by deposit competition.
    uint256 public override bufferTargetWad;

    /// @notice HP-30/34 snapshot: totalAssets at the last settlement (or the
    ///         principal-adjusted baseline). Gains are measured against it.
    uint256 public lastSettledAssets;

    /// @notice R11 arrears ledger, deposit-asset units. The protocol leg of a
    ///         settle is gathered from INSTANT liquidity only; under
    ///         engineered illiquidity the gathered amount can fall short of
    ///         the intended protocol payment. Before R11 the shortfall
    ///         was silently forgiven — `lastSettledAssets` advanced to
    ///         `totalAssets()` unconditionally, so the unpaid remainder was
    ///         never chargeable again and a curator-depositor could dodge the
    ///         protocol leg by draining liquidity ahead of the permissionless
    ///         crank. The
    ///         shortfall is now carried here and paid FIRST on the next
    ///         settle, ahead of that window's protocol leg and ahead of any
    ///         curator leg. Single-asset vault (one `asset()`, one curator,
    ///         one revenueDistributor) ⇒ a bare scalar, not a per-key map.
    ///         Not an admin parameter: no setter exists, so N2 does not apply.
    ///         INVARIANT: `Σ gathered protocol legs + owedProtocol` equals
    ///         `Σ intended protocol legs` — no leg is ever forgiven.
    ///         This is a senior liability, so `totalAssets()` excludes it from
    ///         ERC-4626 share value until the reserved assets are delivered.
    uint256 public owedProtocol;

    // -----------------------------------------------------------------
    // Carry-spine curator fee leg (docs/CARRY-SPINE-DESIGN.md §1, §3)
    // -----------------------------------------------------------------
    // The compact `CuratorIncentiveFacet` now owns bounded affiliate,
    // fee-first-loss vesting and curator-share TWA state. This vault keeps the
    // recognition, idle accounting and protocol-first arrears ordering. Payment
    // delivery runs through the facet under this vault's settlement guard;
    // custody and authenticated PointsSystem/registry identity remain this vault. Registry
    // `settlePayment` remains intentionally unused: the primary template keeps
    // its exact-once push-to-distributor then `recordPayment` attribution path.

    /// @notice HP-2 three-way split, curator leg: the curator's declared
    ///         share of realized gain (WAD), paid at settlement in the
    ///         vault's deposit asset. Market-discovered: the curator prices
    ///         the fee, depositors price the curator by arriving or leaving.
    ///         NEVER counted toward `recordPayment` — only the PROTOCOL cut
    ///         may feed the redemption ranking + avoidance rate (HP-35b),
    ///         otherwise a curator could rank on money paid to itself.
    /// @notice Gate on curator-fee increases. Mirrors the registry's
    ///         `DECLARE_GATE_S` on the protocol-rate declaration.
    uint256 public constant CURATOR_FEE_GATE_S = 7 days;

    // -----------------------------------------------------------------
    // CS-3 containment: carry coverage + LE recall (ported from
    // DeploymentVaultBase — docs/CS3-CONTAINMENT-DESIGN.md §7, ruling C5)
    // -----------------------------------------------------------------

    /// @notice Cdp. Carries BOTH roles now (OWNER RULING 2026-09-07): the
    ///         target of the R4 coverage auto-poke, AND the authority the
    ///         `onlyLiquidationEngine` gate derives from. Wired SET-ONCE by the
    ///         owner (`setCdpContract`) and it is the ONLY wire — there is no
    ///         stored engine address and no setter that accepts one.
    ///
    ///         Unset is fail-safe in both roles: the poke is a silent no-op
    ///         (exactly as on the DV, `DeploymentVaultBase.sol:1063`) and
    ///         `liquidationEngine()` resolves to `address(0)`, so
    ///         `repayUserDebt` reverts and the vault is merely un-recallable.
    ///         It also cannot be registered as a coverage venue in that state
    ///         only if its funds probe fails — see `retrievableCdt`.
    address public cdpContract;

    /// @notice Carry-spine cost-basis ledger (CS-1, docs/CARRY-SPINE-DESIGN.md
    ///         §2; lifted one layer by T15, docs/CS3-CONTAINMENT-DESIGN.md §2):
    ///         per-user DEPOSITED PRINCIPAL in deposit-token units (== CDT value
    ///         1:1, peg-book). Deposits add the asset amount, withdrawals and LE
    ///         recalls subtract (floored at zero). NEVER includes yield — the cap
    ///         in `coverageOf` is what stops a marked-up venue quote from minting
    ///         zero-rating coverage (HP-38b).
    /// @dev    Lenders accrue a principal entry too, harmlessly: coverage only
    ///         ever materialises for an address Cdp has stamped in
    ///         `venueCoverageClaimedBy`. Byte-for-byte how DeploymentVaultBase
    ///         already behaves.
    mapping(address => uint256) public override depositPrincipal;

    // =================================================================
    // Events
    // =================================================================

    event OwnerSet(address indexed owner);
    event CuratorSet(address indexed curator);
    event CuratorProposed(address indexed curator);
    event GuardianSet(address indexed guardian);
    event AllocatorSet(address indexed allocator, bool enabled);
    event SupplyQueueSet(address indexed caller, address[] queue);
    event WithdrawQueueSet(address indexed caller, address[] queue);
    event CapSet(address indexed venue, uint256 cap);
    event PendingCapSubmitted(address indexed venue, uint256 cap, uint64 validAt);
    event PendingCapRevoked(address indexed venue);
    event Reallocated(address indexed caller, uint256 totalWithdrawn, uint256 totalSupplied);
    event ProtocolPaymentSettled(uint256 gain, uint256 paid);
    /// @notice R11: part of the intended protocol leg could not be gathered
    ///         from instant liquidity and was carried forward instead of
    ///         being forgiven.
    event ProtocolPaymentOwed(uint256 added, uint256 totalOwed);
    /// @notice R11: carried-forward arrears were (partly) collected.
    event ProtocolArrearsPaid(uint256 paid, uint256 remainingOwed);
    event ProtocolRateDeclared(uint256 rateWad);
    event CuratorFeeDeclared(uint256 feeWad, uint64 validAt);
    event CuratorFeeSet(uint256 feeWad);
    event CuratorFeeSettled(address indexed curator, uint256 amount);
    event CuratorAffiliateSet(address indexed affiliate, uint256 shareWad);
    event CuratorAffiliateProposed(address indexed affiliate, uint256 shareWad);
    event CuratorAffiliateFeeSettled(address indexed affiliate, uint256 amount);
    event CuratorFeeBuffered(uint256 indexed epoch, uint256 amount, uint256 bufferTotal);
    event BufferedFeesWithdrawn(
        address indexed curator, address indexed affiliate, uint256 amount, uint256 throughEpoch
    );
    event RealizedLoss(uint256 newLoss, uint256 lossRatioWad, uint256 absorbedFromBuffer);
    event CuratorLossQueued(uint256 loss, uint256 basis, uint256 totalLoss);
    event CuratorLossSlashSucceeded(uint256 loss, uint256 lossRatioWad);
    event RedemptionServed(address indexed lender, uint256 usdcServed, uint256 cdtIn);
    event BufferRebalanced(uint256 movedCdt, uint256 deployed);
    event BufferTargetSet(uint256 targetWad);
    event InitialCarryRecognized(
        address indexed user, uint256 pairedAssets, uint256 retainedCdt, uint256 shares, uint256 deployed
    );
    /// @notice CS-3: an LE recall was served. `sent` is the CDT delivered
    ///         (post Transmuter usage fee on a paired-asset instance); the LE
    ///         balance-delta measures its own side and does not trust this.
    event RecallServed(address indexed user, uint256 requested, uint256 sent);
    event CdpContractSet(address indexed cdpContract);

    // =================================================================
    // Errors
    // =================================================================

    error NotOwner();
    error NotCurator();
    error NotAllocator();
    error NotGuardianOrCurator();
    error NotRedemptionEngine();
    error HeldLedgerMismatch(uint256 held, uint256 tracked);
    error SharesNotTransferable();
    error ReceiverMustBeSender();
    error DepositMustUseCuratorAllocator(address caller);
    error OnlyCuratorAllocator(address caller);
    error ZeroAddress();
    error TimelockOutOfBounds();
    error MaxQueueLengthExceeded();
    error UnknownVenue(address venue);
    error ZeroCapVenue(address venue);
    error DuplicateVenue(address venue);
    error MissingVenue(address venue);
    error NoPendingCap(address venue);
    error TimelockNotElapsed();
    error AlreadySet();
    error ReallocationNotNetZero(uint256 withdrawn, uint256 supplied);
    error BufferTargetTooHigh();
    error InvalidDecimals(address token, uint8 decimals);
    error CuratorFeeTooHigh();
    error NotLiquidationEngine();
    error UnauthorizedInternalCaller();
    error CdpContractAlreadyWired();
    error CdpContractNotWired();
    error CuratorNotAccepted();
    error PendingCuratorLoss();
    error ZeroSharesMinted();

    // =================================================================
    // Modifiers
    // =================================================================

    modifier onlyOwner() {
        _requireOwner();
        _;
    }

    function _requireOwner() private view {
        if (msg.sender != owner) revert NotOwner();
    }

    modifier onlyCurator() {
        _requireCurator();
        _;
    }

    function _requireCurator() private view {
        if (msg.sender != curator) revert NotCurator();
    }

    modifier onlyAllocator() {
        _requireAllocator();
        _;
    }

    function _requireAllocator() private view {
        // Allocator mappings are temporary setup authority. Once the owner is
        // removed, no address it pre-authorized may retain capital-routing
        // power; only the active curator survives as an explicit role.
        if (msg.sender != curator && (owner == address(0) || !isAllocator[msg.sender])) {
            revert NotAllocator();
        }
    }

    /// @dev CS-3 ruling C5: `repayUserDebt` burns a user's shares and sends CDT
    ///      to `msg.sender`, so the caller gate is the sharp edge of this whole
    ///      change (HP-A19). OWNER RULING 2026-09-07 removed the stored address
    ///      and its setter entirely: the gate READS LIVE from the Cdp. It cannot
    ///      be mis-typed, it cannot drift if the Cdp re-wires, and there is no
    ///      "wire the LE after the Cdp" ordering to get wrong. `cdpContract`
    ///      unset ⇒ resolves to `address(0)` ⇒ every call reverts (fail-safe).
    modifier onlyLiquidationEngine() {
        _requireLiquidationEngine();
        _;
    }

    function _requireLiquidationEngine() private view {
        if (msg.sender != _liquidationEngineFor(cdpContract)) revert NotLiquidationEngine();
    }

    /// @notice The ONLY address permitted to call `repayUserDebt`, derived live
    ///         from `Cdp.liquidationEngine()`. Public so a deploy-conformance
    ///         `require` can prove the derivation end to end rather than
    ///         trusting a stored copy.
    function liquidationEngine() public view returns (address) {
        return _liquidationEngineFor(cdpContract);
    }

    function _liquidationEngineFor(address cdpAddr) internal view returns (address) {
        return CuratorIncentiveFacet(Incentives.layout().facet).liquidationEngineFor(cdpAddr);
    }

    function _isLiveCanonicalCdp(address cdpAddr) internal view returns (bool) {
        return CuratorIncentiveFacet(Incentives.layout().facet).isLiveCanonicalCdp(address(registry), cdpAddr);
    }

    /// @dev R4 coverage auto-poke. Settles the owner's covered interest window
    ///      at the CURRENT (pre-withdraw) coverage before the withdraw shrinks
    ///      it. `Cdp._accruePosition` clamps with
    ///      `cov = min(covNow, p.coveredAtLastAccrual)` (Cdp.sol:4140), so a
    ///      coverage drop mid-window retro-charges the ENTIRE window at the
    ///      reduced figure; poking first settles the window at the real
    ///      coverage.
    ///
    ///      The modifier remains on the PUBLIC `withdraw`/`redeem` entrypoints
    ///      so accrual happens before any vault mutation and before the allocator
    ///      synchronizes the reduced principal. Cdp now reads allocator
    ///      `principalOf`; the vault's guard-dependent `coverageOf` is only a
    ///      legacy observer. Deposits are not poked because they do not shrink
    ///      coverage.
    ///
    ///      Reentrancy: safe. The callee is `cdpContract`, wired set-once by the
    ///      owner (never user-supplied), and `Cdp.accrue` is itself
    ///      `nonReentrant`. Everything reachable from it is either a `view`
    ///      (STATICCALL — allocator `principalOf`, SystemDiscounts, Oracle:
    ///      cannot write state, cannot move tokens) or
    ///      the single non-view `Debt.recordAccruedInterest`, which is `onlyCdp`
    ///      and makes no further external calls. No path re-enters this vault
    ///      mutably. And because the poke is the FIRST statement of the call, no
    ///      vault state has been read or cached yet, so even a hypothetical
    ///      re-entry has no stale value to exploit — every read below happens
    ///      afterwards, under the guard.
    modifier pokeCoverageAccrual(address owner_) {
        _pokeCoverageAccrual(owner_);
        _;
    }

    function _pokeCoverageAccrual(address owner_) private {
        _tryDelegateIncentives(abi.encodeCall(CuratorIncentiveFacet.pokeCoverage, (cdpContract, owner_)));
    }

    modifier onlyRedemptionEngine() {
        _requireRedemptionEngine();
        _;
    }

    function _requireRedemptionEngine() private view {
        // G1: the engine is read from the registry (single source of truth), so
        // every listed vault is redemption-wired by construction — no per-vault
        // setter to forget, no way to opt out of redemption/slashing.
        address engine = registry.redemptionEngine();
        if (msg.sender != engine || engine == address(0)) {
            revert NotRedemptionEngine();
        }
    }

    // =================================================================
    // Constructor
    // =================================================================

    struct CoreParams {
        address owner;
        address asset; // CDT or USDC
        string name;
        string symbol;
        address cdt;
        address registry;
        address drawTracker;
        address revenueDistributor;
        uint256 timelock;
        uint256 bufferTargetWad;
    }

    constructor(CoreParams memory p, address deploymentVaultFactory, address incentiveFacet)
        ERC20(p.name, p.symbol)
        ERC4626(IERC20(p.asset))
    {
        if (
            p.owner == address(0) || p.asset == address(0) || p.cdt == address(0) || p.registry == address(0)
                || p.revenueDistributor == address(0) || deploymentVaultFactory == address(0)
                || incentiveFacet.code.length == 0
        ) revert ZeroAddress();
        // USDC instances need the draw-tracker seam for buffer re-conversion.
        if (p.asset != p.cdt && p.drawTracker == address(0)) revert ZeroAddress();
        if (p.timelock < MIN_TIMELOCK || p.timelock > MAX_TIMELOCK) revert TimelockOutOfBounds();
        if (p.bufferTargetWad > WAD) revert BufferTargetTooHigh();
        uint8 cdtDecimals = ERC20(p.cdt).decimals();
        if (cdtDecimals != 18) revert InvalidDecimals(p.cdt, cdtDecimals);
        uint8 assetDecimals = ERC20(p.asset).decimals();
        if (assetDecimals > 77) revert InvalidDecimals(p.asset, assetDecimals);

        owner = p.owner;
        cdt = IERC20(p.cdt);
        registry = ICuratorRegistry(p.registry);
        drawTracker = ITransmuterDrawTracker(p.drawTracker);
        revenueDistributor = p.revenueDistributor;
        timelock = p.timelock;
        bufferTargetWad = p.bufferTargetWad;
        Incentives.Layout storage incentiveState = Incentives.layout();
        incentiveState.facet = incentiveFacet;
        incentiveState.epochZero = uint64(block.timestamp);
        incentiveState.deploymentVaultFactory = deploymentVaultFactory;
        incentiveState.pairedScale = DecimalNormalizer.scale(assetDecimals);
        incentiveState.pairedDecimals = assetDecimals;
        if (msg.sender.code.length != 0) {
            (bool ok, bytes memory ret) =
                msg.sender.staticcall(abi.encodeCall(ICuratorVaultSatelliteFactoryView.satellitesOf, (address(this))));
            if (ok && ret.length == 64) {
                (incentiveState.bondEscrow, incentiveState.carryLedger) = abi.decode(ret, (address, address));
                if (incentiveState.carryLedger != address(0)) {
                    (bool reserveOk, bytes memory reserveRet) = msg.sender.staticcall(
                        abi.encodeCall(ICuratorVaultSatelliteFactoryView.keeperExecutionReserveLedgerOf, (address(this)))
                    );
                    if (reserveOk && reserveRet.length == 32) {
                        incentiveState.keeperReserveLedger = abi.decode(reserveRet, (address));
                        if (incentiveState.keeperReserveLedger != address(0)) {
                            incentiveState.keeperReserveFactory = msg.sender;
                        }
                    }
                }
            }
        }

        emit OwnerSet(p.owner);
        emit BufferTargetSet(p.bufferTargetWad);
    }

    // =================================================================
    // ERC-4626 identity: virtual-shares defense, non-transferable shares
    // =================================================================

    function _decimalsOffset() internal view override returns (uint8) {
        // A virtual-share multiplier is safe for ordinary <=18-decimal assets,
        // but applying it to a high-decimal native amount can overflow the
        // ERC-4626 mulDiv input before any economic limit is reached. Keep the
        // inflation defense for the protocol's normal asset range and use a
        // one-to-one virtual unit for higher-decimal assets.
        return Incentives.layout().pairedDecimals > 18 ? 0 : DECIMALS_OFFSET;
    }

    /// @dev Mint/burn only — shares are non-transferable (house rule).
    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) revert SharesNotTransferable();
        _delegateIncentives(abi.encodeCall(CuratorIncentiveFacet.checkpointShares, (from, to, value)));
        super._update(from, to, value);
    }

    function approve(address, uint256) public pure override(ERC20, IERC20) returns (bool) {
        revert SharesNotTransferable();
    }

    function transferFrom(address, address, uint256) public pure override(ERC20, IERC20) returns (bool) {
        revert SharesNotTransferable();
    }

    // =================================================================
    // totalAssets = gross pooled assets - senior protocol arrears
    // =================================================================

    /// @notice ERC-4626 shareholder backing. Gross pooled assets are idle,
    ///         the CDT buffer (peg-book 1:1), and venue positions; recognized
    ///         unpaid protocol arrears are senior and therefore excluded.
    ///         This prevents an incumbent from redeeming the assets reserved
    ///         for a carried obligation and leaving it to later depositors.
    function totalAssets() public view override(ERC4626) returns (uint256) {
        return _zeroFloorSub(_grossAssets(), _feeLiabilities());
    }

    function _feeLiabilities() private view returns (uint256) {
        return owedProtocol + Incentives.layout().unfundedFeeTotal;
    }

    /// @dev Physical pooled assets before the senior arrears liability. Keep
    ///      this separate from the ERC-4626 value boundary: settlement needs
    ///      to move the physical assets, while share conversions must see only
    ///      the residual that belongs to shareholders.
    function _grossAssets() internal view returns (uint256) {
        return idleLedger + _canonicalToAsset(cdtBufferLedger, Math.Rounding.Floor) + _venueTotal();
    }

    function _venueTotal() internal view returns (uint256 sum) {
        address[] memory venues = withdrawQueue;
        return CuratorIncentiveFacet(Incentives.layout().facet).venueTotal(venues, address(this));
    }

    // =================================================================
    // Deposit / withdraw with queue walks + ledger accounting
    // =================================================================

    /// @dev Pulls assets + mints (super), credits idle, lifts the principal
    ///      baseline (deposits are not curator gains), then walks supplyQueue.
    function _deposit(address caller, address receiver, uint256 assets, uint256 shares) internal override nonReentrant {
        address routedBy = registry.curatorAllocator();
        if (caller != routedBy) revert DepositMustUseCuratorAllocator(caller);
        if (receiver == address(0)) revert ZeroAddress();
        super._deposit(caller, receiver, assets, shares);
        idleLedger += assets;
        _baselineAdd(assets);
        // CS-1 cost basis: the allocator names the actual depositor as receiver,
        // so the user's vault-local basis follows the shares minted to that user.
        depositPrincipal[receiver] += _assetToCanonical(assets, Math.Rounding.Floor);
        // Registry AUM is credited by CuratorAllocator only after this deposit
        // returns, so include the in-flight principal in any supply-loss basis.
        _supplyToQueue(assets, _managedBasis() + assets);
        _checkHeldLedgers();
    }

    /// @dev Gathers liquidity into idle (idle first, then withdrawQueue),
    ///      burns + transfers (super), debits idle, lowers the principal
    ///      baseline (withdrawals are not curator losses).
    function _withdraw(address caller, address receiver, address owner_, uint256 assets, uint256 shares)
        internal
        override
    {
        if (receiver != caller || owner_ != caller) revert ReceiverMustBeSender();
        // CS-1: the pro-rata basis must be read BEFORE `super._withdraw` burns.
        uint256 sharesBefore = balanceOf(owner_);
        _pullForWithdraw(assets);
        if (shares != 0) {
            ICuratorAllocatorBurn(registry.curatorAllocator()).onSharesBurned(owner_, shares, assets);
        }
        super._withdraw(caller, receiver, owner_, assets, shares);
        idleLedger -= assets;
        _baselineSub(assets);
        // CS-1 cost basis: an exit consumes principal in proportion to the
        // SHARES it burns, never to the assets it received. See
        // `_debitPrincipalProRata`.
        _debitPrincipalProRata(owner_, shares, sharesBefore);
        // Owner ruling (overrides the v1 "below-target top-up not done" note):
        // a withdrawal that drops instant liquidity below the buffer target
        // replenishes it in the SAME tx — no crank. Best-effort, never reverts.
        _refillBuffer();
        _checkHeldLedgers();
    }

    /// @dev Below-target buffer top-up. When idle + CDT buffer fell below the
    ///      buffer target (bufferTargetWad × gross physical assets), pull the
    ///      shortfall from withdrawQueue venues into idle — head→tail, best-effort
    ///      (each `_withdrawFromVenue` is try/catch). For a DeploymentVault
    ///      venue this cascades into ITS auto-recall / sUSDe cooldown, waking
    ///      illiquid capital for the next exit. No-op when bufferTargetWad==0.
    function _refillBuffer() internal {
        uint256 targetAbs = _grossAssets().mulDiv(bufferTargetWad, WAD);
        uint256 buffered = idleLedger + _canonicalToAsset(cdtBufferLedger, Math.Rounding.Floor);
        if (buffered >= targetAbs) return;
        _drainQueueInto(targetAbs - buffered);
    }

    /// @dev EIP-170: the single head→tail withdrawQueue drain shared verbatim by
    ///      `_refillBuffer` and `_pullForWithdraw` (the two loops were
    ///      byte-identical). Best-effort — `_withdrawFromVenue` try/catches each
    ///      venue — and credits `idleLedger` by exactly what arrived.
    function _drainQueueInto(uint256 need) private {
        bool worthlessOnly = need == type(uint256).max;
        uint256 len = withdrawQueue.length;
        for (uint256 i = 0; i < len && (worthlessOnly || need > 0); i++) {
            address venue = withdrawQueue[i];
            if (worthlessOnly && _venueMaxWithdraw(venue) != 0) continue;
            uint256 got = _withdrawFromVenue(venue, worthlessOnly ? 1 : need);
            idleLedger += got;
            if (!worthlessOnly) need = got >= need ? 0 : need - got;
        }
    }

    /// @dev Exploit tripwire (state-vs-balance, owner requirement): the vault's
    ///      real held balances must always cover its instant-liquidity ledgers.
    ///      A drain that bypasses a ledger trips this immediately. `>=` tolerates
    ///      donations and venue-deployed capital (not held here). Called as the
    ///      last line of every path that moves idle asset or the CDT buffer.
    function _checkHeldLedgers() internal {
        _delegateIncentives(abi.encodeCall(CuratorIncentiveFacet.checkHeldLedgers, ()));
    }

    /// @notice Deposits fail closed while physical assets do not fully reserve
    ///         recognized protocol arrears. Otherwise new principal would fill
    ///         the old deficit before acquiring any ERC-4626 share value.
    function maxDeposit(address) public view override(ERC4626) returns (uint256) {
        return Incentives.layout().pendingLoss == 0 && _grossAssets() >= _feeLiabilities() ? type(uint256).max : 0;
    }

    function maxMint(address receiver) public view override(ERC4626) returns (uint256) {
        return maxDeposit(receiver);
    }

    /// @notice Bound to REAL instant liquidity (idle + venue maxWithdraw,
    ///         plus the CDT buffer on a CDT instance) so a request never
    ///         burns more shares than the vault can serve (DeploymentVaultBase
    ///         H11 precedent).
    function maxWithdraw(address owner_) public view override(ERC4626) returns (uint256) {
        uint256 claim = convertToAssets(balanceOf(owner_));
        uint256 liquid = _instantLiquidity();
        return claim < liquid ? claim : liquid;
    }

    function maxRedeem(address owner_) public view override(ERC4626) returns (uint256) {
        uint256 bal = balanceOf(owner_);
        uint256 maxA = maxWithdraw(owner_);
        uint256 claim = convertToAssets(bal);
        if (claim <= maxA) return bal;
        return convertToShares(maxA);
    }

    /// @dev R4 poke placement. The coverage poke is the outer modifier and
    ///      therefore runs before the reentrancy guard. The wrappers also
    ///      realize venue loss and apply first-loss fees before the final
    ///      ERC-4626 quote/burn. `deposit`/`mint` are not poked because a
    ///      deposit only ever grows coverage.
    function withdraw(uint256 assets, address receiver, address owner_)
        public
        override(ERC4626)
        pokeCoverageAccrual(owner_)
        nonReentrant
        returns (uint256 shares)
    {
        _clearPendingLoss();
        uint256 maximum = maxWithdraw(owner_);
        if (assets > maximum) revert ERC4626ExceededMaxWithdraw(owner_, assets, maximum);
        _pullForWithdraw(assets);
        _clearPendingLoss();
        shares = previewWithdraw(assets);
        uint256 supply = totalSupply();
        if (shares != 0 && (shares >= supply || (assets == maximum && balanceOf(owner_) == supply))) {
            // A fixed-asset withdrawal can round to the final share supply
            // while a zero-valued venue position still exists. Retire it and
            // apply fee-first-loss recovery before fixing the terminal quote.
            _drainQueueInto(type(uint256).max - 1);
            _requireNoVenuePositions();
            _clearPendingLoss();
            maximum = maxWithdraw(owner_);
            if (assets > maximum) revert ERC4626ExceededMaxWithdraw(owner_, assets, maximum);
            shares = previewWithdraw(assets);
        }
        _withdraw(msg.sender, receiver, owner_, assets, shares);
    }

    function redeem(uint256 shares, address receiver, address owner_)
        public
        override(ERC4626)
        pokeCoverageAccrual(owner_)
        nonReentrant
        returns (uint256 assets)
    {
        assets = _prepareRedeem(owner_, shares);
        _withdraw(msg.sender, receiver, owner_, assets, shares);
    }

    /// @notice Allocator convenience exit; assets and share ownership remain
    ///         with `user`, while the allocator receives only the return value.
    function allocatorRedeem(address user, uint256 shares)
        external
        pokeCoverageAccrual(user)
        nonReentrant
        returns (uint256 assets)
    {
        if (msg.sender != registry.curatorAllocator()) revert OnlyCuratorAllocator(msg.sender);
        assets = _prepareRedeem(user, shares);
        _withdraw(user, user, user, assets, shares);
    }

    function _prepareRedeem(address owner_, uint256 shares) internal returns (uint256 assets) {
        _clearPendingLoss();
        // A final supply exit must retire every withdrawable or provably
        // worthless venue position before its quote. Otherwise idle backing
        // could let the last shares burn while venue principal and fee-first-
        // loss capital remain orphaned.
        if (shares != 0 && shares == totalSupply()) {
            _drainQueueInto(type(uint256).max - 1);
            _requireNoVenuePositions();
            _clearPendingLoss();
        }
        uint256 maximum = maxRedeem(owner_);
        if (shares > maximum) revert ERC4626ExceededMaxRedeem(owner_, shares, maximum);
        assets = previewRedeem(shares);
        _pullForWithdraw(assets);
        _clearPendingLoss();
    }

    function _clearPendingLoss() internal {
        if (Incentives.layout().pendingLoss != 0 && !_processPendingLoss()) {
            revert PendingCuratorLoss();
        }
    }

    // =================================================================
    // Reallocate (allocator; net-zero invariant)
    // =================================================================

    struct Reallocation {
        address venue;
        uint256 targetAssets; // desired position value, deposit-asset units
    }

    /// @notice Move assets between venues toward target balances. Withdrawals
    ///         run first (crediting idle), then supplies (debiting idle). The
    ///         NET-ZERO invariant (`totalWithdrawn == totalSupplied`) means a
    ///         reallocation can never net-extract vault assets.
    function reallocate(Reallocation[] calldata allocations) external onlyAllocator nonReentrant {
        uint256 totalWithdrawn;
        uint256 totalSupplied;

        // Pass 1: withdrawals (target < current).
        for (uint256 i = 0; i < allocations.length; i++) {
            address venue = allocations[i].venue;
            if (venueCap[venue] == 0 && !_inWithdrawQueue[venue]) revert UnknownVenue(venue);
            uint256 current = _venueAssets(venue);
            uint256 target = allocations[i].targetAssets;
            if (target < current) {
                uint256 got = _withdrawFromVenue(venue, current - target);
                idleLedger += got;
                totalWithdrawn += got;
            }
        }

        // Pass 2: supplies (target > current), capped by the venue cap.
        for (uint256 i = 0; i < allocations.length; i++) {
            address venue = allocations[i].venue;
            uint256 current = _venueAssets(venue);
            uint256 target = allocations[i].targetAssets;
            if (target > current) {
                uint256 want = target - current;
                uint256 cap = venueCap[venue];
                uint256 headroom = cap > current ? cap - current : 0;
                if (want > headroom) want = headroom;
                if (want > idleLedger) want = idleLedger;
                uint256 supplied = _supplyToVenue(venue, want, _managedBasis());
                idleLedger -= supplied;
                totalSupplied += supplied;
            }
        }

        if (totalWithdrawn != totalSupplied) {
            revert ReallocationNotNetZero(totalWithdrawn, totalSupplied);
        }
        emit Reallocated(msg.sender, totalWithdrawn, totalSupplied);
        _checkHeldLedgers();
    }

    // =================================================================
    // Protocol payment (HP-30/34/38c)
    // =================================================================

    /// @notice PERMISSIONLESS. Checkpoint the time-segmented APR allowance,
    ///         realize gains since the last snapshot, pay the protocol leg, then
    ///         `registry.recordPayment`. No new charge arises on zero/negative
    ///         gain (zeroFloorSub; losses still liquidate), though previously
    ///         recognized arrears remain collectible on that path.
    ///
    ///         PAYMENT MUST BE CDT (OWNER RULING 2026-07-21). The registry
    ///         ledger (`recordPayment` / `trackedAum`) is CDT-value WAD, so
    ///         the payment is denominated in CDT:
    ///         - CDT-denominated instance (`asset()==cdt`): the gathered payment
    ///           IS CDT — transfer + `recordPayment` directly, no conversion.
    ///         - Non-CDT instance: force-convert the gathered deposit-asset
    ///           payment → CDT via the Transmuter's PUBLIC `transmute` path
    ///           (the vault's `drawTracker` address). The HP-13 utilization fee
    ///           reduces the received CDT — INTENDED: a vault that pays in a
    ///           non-CDT asset records less cumulative payment observability.
    ///           No try/catch: if the transmuter genuinely
    ///           cannot convert, this PERMISSIONLESS settle simply reverts and
    ///           is retried later; declared APR remains the queue rank key.
    ///         Returns the CDT actually recorded.
    function settleProtocolPayment() external nonReentrant returns (uint256 paidCdt) {
        _applyPendingCuratorFee();
        // Close the elapsed APR segment even when this settlement has no gain.
        uint256 allowance = registry.checkpointAprAllowance(address(this));
        // First-loss absorption changes fee-buffer capital back into shareholder
        // backing. Process it before measuring gain; the unchanged high-water
        // baseline makes that recovery close the existing deficit before any
        // later gain becomes chargeable.
        bool incentivesReady = _processPendingLoss();
        uint256 ta = totalAssets();
        uint256 gain = _zeroFloorSub(ta, lastSettledAssets);
        // R11: arrears from earlier partial-liquidity settles keep this crank
        // live even on a zero-gain window — the obligation was already
        // recognized then, so collecting it later is restitution, not a new
        // charge. Gains-only posture is untouched: `windowPay` below is capped
        // by `gain`.
        uint256 arrears = owedProtocol;
        uint256 curatorArrears = Incentives.layout().unfundedFeeTotal;
        if (gain == 0 && arrears == 0 && curatorArrears == 0) return 0;

        // Owner ruling 2026-09-08: unused allowance carries forward. Consume
        // the full recognized protocol leg now, before liquidity gathering;
        // any unpaid portion becomes owedProtocol and cannot be charged twice.
        // A downstream revert rolls this registry write back atomically.
        uint256 windowPay =
            Math.min(_canonicalToAsset(allowance, Math.Rounding.Floor), gain);
        if (windowPay != 0) {
            registry.consumeAprAllowance(address(this), _assetToCanonical(windowPay, Math.Rounding.Floor));
        }
        // HP-2 three-way split (docs/CARRY-SPINE-DESIGN.md §3): the curator's
        // declared cut of the SAME realized gain, capped so protocol + curator
        // never exceed it. The residual stays in the vault backing share price
        // — the user cut. An unset curator (address 0) earns nothing rather
        // than bricking this permissionless settle with a transfer-to-zero.
        // The cap is against THIS window's protocol leg only: arrears are a
        // prior window's obligation and must not shrink the curator's cap
        // (they take priority in the settlement order below instead).
        uint256 recognizedCurator = _recognizeCuratorIncentives(gain, windowPay, ta);
        // R11: arrears ride at the FRONT of the protocol leg, so the
        // protocol-first `min()` below pays them ahead of this window's
        // protocol payment and ahead of any curator comp.
        uint256 protocolPay = arrears + windowPay;
        uint256 curatorPay = curatorArrears + recognizedCurator;
        if (protocolPay == 0 && curatorPay == 0) {
            // Nothing owed: the gain is now recognized.
            lastSettledAssets = ta;
            return 0;
        }

        // Gather both legs into idle (realized ⇒ withdrawable). Partial if
        // instant liquidity is short — PROTOCOL FIRST: the ranking teeth
        // (HP-38c) are never shorted in favor of curator comp.
        _pullForWithdraw(protocolPay + curatorPay);
        uint256 actual = protocolPay < idleLedger ? protocolPay : idleLedger;
        uint256 settledNative;
        if (actual > 0) {
            (settledNative, paidCdt) = abi.decode(
                _delegateIncentives(
                    abi.encodeCall(
                        CuratorIncentiveFacet.deliverProtocolPayment,
                        (actual, asset(), address(cdt), address(registry), address(drawTracker), revenueDistributor)
                    )
                ),
                (uint256, uint256)
            );
            idleLedger -= settledNative;
        }

        // [R11: record the un-gathered or non-representable remainder instead
        //  of forgiving it. `settledNative` is the balance-delta proven amount
        //  consumed by the conversion, so >18-decimal dust remains both held
        //  and owed until a later settlement can combine it into a full unit.]
        uint256 newOwed = protocolPay - settledNative;
        if (newOwed != arrears) {
            if (newOwed > arrears) {
                emit ProtocolPaymentOwed(newOwed - arrears, newOwed);
            } else {
                emit ProtocolArrearsPaid(arrears - newOwed, newOwed);
            }
            owedProtocol = newOwed;
        }
        // [/R11]

        // Curator arrears are strictly junior: do not even present value to
        // the incentive facet until every old and current protocol obligation
        // has been delivered. `idleLedger` is already net of the protocol
        // transfer above, so this cannot reuse the same gathered asset.
        uint256 curatorAvailable = newOwed == 0 ? (curatorPay < idleLedger ? curatorPay : idleLedger) : 0;

        // A venue pull above may have retired principal at a realized loss.
        // Slash/forfeit/absorb that durable batch before creating any new fee
        // claim. Failure does not revert protocol/arrears settlement; it simply
        // leaves this window's curator amount in shareholder backing.
        if (incentivesReady && Incentives.layout().pendingLoss != 0) {
            incentivesReady = _processPendingLoss();
        }
        if (incentivesReady && curatorAvailable > 0) {
            uint256 funded = _fundCuratorIncentives(curatorAvailable);
            idleLedger -= funded;
        }

        // R11: on a GAIN window the whole gain is now recognized, so re-basing
        // to post-payment shareholder backing is right (the user residual
        // raises the base). On a ZERO-GAIN window, paying arrears reduces gross
        // assets and owedProtocol by the same amount, so `totalAssets()` does
        // not move. Leave the baseline unchanged; lowering it would forgive an
        // unrecovered venue loss and make the next recovery chargeable again.
        if (gain > 0) {
            lastSettledAssets = totalAssets();
        }
        emit ProtocolPaymentSettled(gain, paidCdt);
        _checkHeldLedgers();
    }

    /// @notice Curator-facing wrapper for the registry's protocol-rate
    ///         declaration (docs/CARRY-SPINE-DESIGN.md §3). Without this a
    ///         plain CuratorVault could never call `declareRate` (registry
    ///         auth is `msg.sender == vault`, CuratorRegistry.sol:551-552),
    ///         so `declaredRate` sat at 0 forever: the vault paid nothing,
    ///         lived in the bottom redemption bucket, and polluted the
    ///         avoidance rate. The registry's own 7-day gate still applies.
    function declareProtocolRate(uint256 rateWad) external onlyCurator {
        registry.declareRate(address(this), rateWad);
        emit ProtocolRateDeclared(rateWad);
    }

    /// @notice Declare the curator fee (WAD share of realized gain).
    ///         Decreases apply immediately; increases mature after
    ///         `CURATOR_FEE_GATE_S` so depositors can exit first (HP-5
    ///         precedent). Anyone can finalize a matured increase via
    ///         `applyCuratorFee`, and settlement applies it automatically.
    function declareCuratorFee(uint256 feeWad) external onlyCurator {
        _delegateIncentives(msg.data);
    }

    /// @notice Finalize a matured curator-fee increase. Permissionless.
    function applyCuratorFee() external {
        _delegateIncentives(msg.data);
    }

    /// @dev No-op unless a pending curator-fee increase has matured. Called
    ///      at the top of `settleProtocolPayment` so a matured raise applies
    ///      automatically on the next settle.
    function _applyPendingCuratorFee() internal {
        _delegateIncentives(abi.encodeCall(CuratorIncentiveFacet.applyCuratorFee, ()));
    }

    function curatorFeeWad() external view returns (uint256) {
        return Incentives.layout().curatorFeeWad;
    }

    function pendingCuratorFee() external view returns (uint192 value, uint64 validAt) {
        Incentives.Layout storage s = Incentives.layout();
        return (s.pendingCuratorFeeValue, s.pendingCuratorFeeValidAt);
    }

    // =================================================================
    // Curator alignment facet wrappers
    // =================================================================

    function _delegateIncentives(bytes memory data) internal returns (bytes memory out) {
        (bool ok, bytes memory ret) = _tryDelegateIncentives(data);
        if (!ok) assembly { revert(add(ret, 32), mload(ret)) }
        return ret;
    }

    /// @notice Voluntary paired-token keeper reserve funding. It grants no
    ///         listing, deployed-principal, fee, or interest eligibility.
    function contributeKeeperReserve(uint256 amountNative) external returns (bytes32 operationId) {
        _forwardKeeperReserve();
    }

    function configureKeeperReserve(bool enabled, uint256 floorNative) external {
        _forwardKeeperReserve();
    }

    function requestKeeperReserveWithdrawal(uint256 tenureId, uint256 shares) external {
        _forwardKeeperReserve();
    }

    function executeKeeperReserveWithdrawal(uint256 tenureId, uint256 amountNative)
        external
        returns (bytes32 operationId)
    {
        _forwardKeeperReserve();
    }

    /// @dev Terminates the external call; only the four modifier-free keeper facades may use this.
    ///      The supply leaf must finish its nonReentrant cleanup before returning here. Never
    ///      call from a wrapper with modifiers or pending cleanup: assembly return skips them.
    ///      Match the facade ABI: empty for void, or one word with abi.decode's short-data revert.
    ///      Every assembly path terminates, so temporary memory at the free pointer needs no update.
    function _forwardKeeperReserve() private {
        uint256 contributionSelector = uint32(this.contributeKeeperReserve.selector);
        uint256 executionSelector = uint32(this.executeKeeperReserveWithdrawal.selector);
        address facet = Incentives.layout().facet;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            calldatacopy(ptr, 0, calldatasize())
            let ok := delegatecall(gas(), facet, ptr, calldatasize(), 0, 0)
            let size := returndatasize()
            returndatacopy(ptr, 0, size)
            if iszero(ok) { revert(ptr, size) }
            let selector := shr(224, calldataload(0))
            let returnSize := shl(5, or(eq(selector, contributionSelector), eq(selector, executionSelector)))
            if lt(size, returnSize) { revert(0, 0) }
            return(ptr, returnSize)
        }
    }

    function _tryDelegateIncentives(bytes memory data) internal returns (bool ok, bytes memory out) {
        (ok, out) = Incentives.layout().facet.delegatecall(data);
    }

    /// @notice Credit paired bond recovered from a realized loss into
    ///         shareholder backing while preserving the pre-loss high-water baseline.
    function onCuratorBondRecapitalized(uint256 amount) external {
        if (msg.sender != Incentives.layout().bondEscrow) revert UnauthorizedInternalCaller();
        idleLedger += amount;
    }

    function setCuratorAffiliate(address affiliate, uint256 shareWad) external onlyCurator {
        _delegateIncentives(msg.data);
    }

    function acceptCuratorAffiliate() external {
        _delegateIncentives(msg.data);
    }

    /// @notice Revoke future affiliate fee and loss attribution. Previously
    ///         buffered fees keep their historical payee and remain withdrawable.
    function renounceCuratorAffiliate() external {
        _delegateIncentives(msg.data);
    }

    function curatorAffiliate() external view returns (address) {
        Incentives.Layout storage s = Incentives.layout();
        return s.affiliateConsented ? s.affiliate : address(0);
    }

    function curatorAffiliateShareWad() external view returns (uint256) {
        return Incentives.layout().affiliateShareWad;
    }

    function feeBufferLedger() external view returns (uint256) {
        return Incentives.layout().feeBufferLedger;
    }

    function owedCurator() external view returns (uint256) {
        return Incentives.layout().unfundedFeeTotal;
    }

    function pendingCuratorLoss() external view returns (uint256) {
        return Incentives.layout().pendingLoss;
    }

    function withdrawBufferedFees(uint256) external nonReentrant returns (uint256 paid) {
        paid = abi.decode(_delegateIncentives(msg.data), (uint256));
        _checkHeldLedgers();
    }

    function retryCuratorLoss() external nonReentrant returns (bool complete) {
        complete = _processPendingLoss();
        _checkHeldLedgers();
    }

    function _processPendingLoss() internal returns (bool complete) {
        (bool ok, bytes memory ret) =
            _tryDelegateIncentives(abi.encodeCall(CuratorIncentiveFacet.processLoss, (address(registry))));
        if (!ok) return false;
        return abi.decode(ret, (bool));
    }

    function _recognizeCuratorIncentives(uint256 gain, uint256 protocolPay, uint256 ta)
        internal
        returns (uint256 recognized)
    {
        recognized = abi.decode(
            _delegateIncentives(
                abi.encodeCall(CuratorIncentiveFacet.recognizeGainFees, (gain, protocolPay, ta, address(registry)))
            ),
            (uint256)
        );
    }

    function _fundCuratorIncentives(uint256 amount) internal returns (uint256 funded) {
        funded = abi.decode(_delegateIncentives(abi.encodeCall(CuratorIncentiveFacet.fundFees, (amount))), (uint256));
    }

    // `pendingProtocolPayment()` retired to VaultLens
    // (docs/LENS-MIGRATION-MAP.md, wave 1): display-only composition of the
    // public `totalAssets`/`lastSettledAssets`/`registry.declaredRate` surface.

    // =================================================================
    // Redemption hook (HP-3, engine-only)
    // =================================================================

    /// @notice In-place swap (position NOT closed): the vault delivers USDC to
    ///         redemption engine and keeps the matching CDT (buffer top-up,
    ///         HP-3). The engine aggregates all child proceeds before making
    ///         the single lender transfer, so recipient restrictions cannot be
    ///         misclassified as a child-venue failure.
    ///         lane always settles in USDC (G9): a USDC-denominated vault serves
    ///         from venue instant liquidity; a non-USDC vault must have
    ///         sourced/swapped USDC (a required ruleset) and serves from its
    ///         held USDC balance — otherwise it under-serves and the engine
    ///         refunds the unspent CDT. Exact child-venue failures remain on
    ///         the vault's venue-keyed 12-hour retry path; they do not create
    ///         an aggregate CuratorVault slash. Only the CDT matching the USDC
    ///         actually served is pulled (G2: no leak on under-serve). Auth:
    ///         registry-sourced engine.
    function serveRedemption(uint256 usdcRequested, uint256 cdtIn, address settlementReceiver)
        external
        override
        onlyRedemptionEngine
        nonReentrant
        returns (uint256 usdcServed)
    {
        usdcServed = abi.decode(_delegateIncentives(msg.data), (uint256));
    }

    /// @dev Redemption-facet state/custody primitive. The public wrapper owns
    ///      engine authentication and the transient reentrancy guard; only its
    ///      fixed delegate chain can re-enter the vault as `address(this)`.
    function applyRedemptionState(
        address engine,
        address servedAsset,
        address settlementReceiver,
        uint256 gathered,
        uint256 served,
        uint256 cdtKeep
    ) external {
        if (msg.sender != address(this)) revert UnauthorizedInternalCaller();
        if (asset() == servedAsset) {
            uint256 available = idleLedger + gathered;
            if (served > available) revert HeldLedgerMismatch(served, available);
            idleLedger = available - served;
        } else if (gathered != 0) {
            revert HeldLedgerMismatch(gathered, 0);
        }
        if (cdtKeep != 0) {
            cdt.safeTransferFrom(engine, address(this), cdtKeep);
            cdtBufferLedger += cdtKeep;
        }
        if (served != 0) IERC20(servedAsset).safeTransfer(settlementReceiver, served);
        emit RedemptionServed(settlementReceiver, served, cdtKeep);
        _checkHeldLedgers();
    }

    /// @notice Instantly-serveable deposit-asset (buffer-adjacent + venue
    ///         instant liquidity) — HP-39 queryable capacity.
    function instantLiquidity() external view override returns (uint256) {
        return _instantLiquidity();
    }

    /// @notice `.length` companions for the public queue arrays (whose
    ///         auto-getters are index-only). The lens layer enumerates the
    ///         queues through these (docs/LENS-MIGRATION-MAP.md, wave 1).
    function supplyQueueLength() external view override returns (uint256) {
        return supplyQueue.length;
    }

    function withdrawQueueLength() external view override returns (uint256) {
        return withdrawQueue.length;
    }

    /// @inheritdoc ICuratorVault
    function venueRedemptionRetryAt(address venue) external view override returns (uint64) {
        return Incentives.layout().venueRedemptionRetryAt[venue];
    }

    // `liquidityBands()` (HP-39 3-band UI) retired to VaultLens
    // (docs/LENS-MIGRATION-MAP.md, wave 1): the lens rebuilds it from
    // `instantLiquidity()` + a per-venue `coolingAssets` probe over the
    // withdraw queue (enumerated via `withdrawQueueLength` above) +
    // `totalAssets()`. Informational only — never used in accounting.

    // =================================================================
    // Buffer (HP-11)
    // =================================================================

    function bufferBalance() external view override returns (uint256) {
        return cdtBufferLedger;
    }

    /// @notice Recognize the fixed-destination paired output and CDT buffer
    ///         already delivered by the Cdp-authenticated carry path. The
    ///         CuratorAllocator is the only caller and remains the sole share,
    ///         AUM and position bookkeeper.
    function allocatorRecognizeInitialCarry(
        address user,
        uint256 pairedAssets,
        uint256 retainedCdt
    ) external nonReentrant returns (uint256 shares) {
        shares = abi.decode(_delegateIncentives(msg.data), (uint256));
    }

    /// @dev Facet-only state primitive reached under the public wrapper's
    ///      transient reentrancy guard.
    function applyInitialCarryState(
        address user,
        uint256 pairedAssets,
        uint256 retainedCdt,
        uint256 shares,
        uint256 deployed
    ) external {
        if (msg.sender != address(this)) revert UnauthorizedInternalCaller();
        uint256 canonical = _assetToCanonical(pairedAssets, Math.Rounding.Floor) + retainedCdt;
        uint256 assets = _canonicalToAsset(canonical, Math.Rounding.Floor);
        _mint(user, shares);
        uint256 availableIdle = idleLedger + pairedAssets;
        if (deployed > availableIdle) revert HeldLedgerMismatch(deployed, availableIdle);
        idleLedger = availableIdle - deployed;
        cdtBufferLedger += retainedCdt;
        _baselineAdd(assets);
        depositPrincipal[user] += canonical;
        _checkHeldLedgers();
    }

    /// @notice PERMISSIONLESS crank. When the CDT buffer is ABOVE target,
    ///         push the excess DOWN into venues:
    ///         - CDT instance: deposit the excess CDT straight into venues via
    ///           the supply walk (no conversion needed).
    ///         - USDC instance: convert excess CDT → deposit-asset via the
    ///           draw tracker (CDT→USDC is the DRAW direction, HP-23 budget),
    ///           then deploy. W4-INTEGRATION-PENDING: the draw/retire budget
    ///           and the HP-13 utilization fee live inside the Transmuter
    ///           (M3/W4); this vault only holds the `drawForVault` seam call.
    ///
    ///         NOTE (seam ambiguity, flagged in the module report): the memo
    ///         text references `retireForVault` for buffer re-conversion, but
    ///         retire is USDC→CDT; converting buffer CDT into venue USDC is the
    ///         CDT→USDC DRAW direction, hence `drawForVault` here. Below-target
    ///         top-UP (drawing CDT from elsewhere) is intentionally NOT done in
    ///         v1.
    function rebalanceBuffer() external override nonReentrant {
        _delegateIncentives(msg.data);
    }

    /// @dev Self-only physical-value view for the fixed supply facet.
    function grossAssetsForFacet() external view returns (uint256) {
        if (msg.sender != address(this)) revert UnauthorizedInternalCaller();
        return _grossAssets();
    }

    /// @dev Supply-facet state primitive. `assetOut` is the native deposit
    ///      asset made available by the CDT buffer move; `deployed` is measured
    ///      by custody balance delta inside the facet.
    function applyBufferRebalanceState(
        uint256 movedCdt,
        uint256 assetOut,
        uint256 deployed,
        uint256 newBaseline
    ) external {
        if (msg.sender != address(this)) revert UnauthorizedInternalCaller();
        if (movedCdt > cdtBufferLedger) revert HeldLedgerMismatch(movedCdt, cdtBufferLedger);
        cdtBufferLedger -= movedCdt;
        lastSettledAssets = newBaseline;
        uint256 available = idleLedger + assetOut;
        if (deployed > available) revert HeldLedgerMismatch(deployed, available);
        idleLedger = available - deployed;
        emit BufferRebalanced(movedCdt, deployed);
        _checkHeldLedgers();
    }

    // =================================================================
    // Venue cap management (curator; timelocked RAISE, immediate lower)
    // =================================================================

    /// @notice Curator: set a venue cap. Lowering (or first setting from 0 to
    ///         a lower-or-equal value) is IMMEDIATE; RAISING is timelocked via
    ///         `pendingCap` + `acceptCap`.
    function submitCap(address venue, uint256 newCap) external onlyCurator {
        if (venue == address(0)) revert ZeroAddress();
        uint256 current = venueCap[venue];
        if (newCap <= current) {
            // Immediate lower (guardian-safe direction).
            _setCap(venue, newCap);
            delete pendingCap[venue];
        } else {
            uint64 validAt = uint64(block.timestamp + timelock);
            pendingCap[venue] = PendingUint192({value: uint192(newCap), validAt: validAt});
            emit PendingCapSubmitted(venue, newCap, validAt);
        }
    }

    /// @notice PERMISSIONLESS: apply a pending cap raise once its timelock has
    ///         elapsed.
    function acceptCap(address venue) external {
        PendingUint192 memory p = pendingCap[venue];
        if (p.validAt == 0) revert NoPendingCap(venue);
        if (block.timestamp < p.validAt) revert TimelockNotElapsed();
        _setCap(venue, p.value);
        delete pendingCap[venue];
    }

    /// @notice Guardian (or curator): revoke a pending cap raise. Revoke-only
    ///         — the guardian can never move funds or raise a cap.
    function revokePendingCap(address venue) external {
        if (msg.sender != guardian && msg.sender != curator) {
            revert NotGuardianOrCurator();
        }
        if (pendingCap[venue].validAt == 0) revert NoPendingCap(venue);
        delete pendingCap[venue];
        emit PendingCapRevoked(venue);
    }

    function _setCap(address venue, uint256 newCap) internal {
        _delegateIncentives(abi.encodeCall(CuratorIncentiveFacet.requireDeploymentVault, (venue, newCap)));
        venueCap[venue] = newCap;
        if (newCap > 0 && !_inWithdrawQueue[venue]) {
            if (withdrawQueue.length >= MAX_QUEUE_LENGTH) revert MaxQueueLengthExceeded();
            withdrawQueue.push(venue);
            _inWithdrawQueue[venue] = true;
        }
        emit CapSet(venue, newCap);
    }

    // =================================================================
    // Queue management (allocator)
    // =================================================================

    /// @notice Set the supply routing queue. Every entry must have a nonzero
    ///         cap; length bounded by MAX_QUEUE_LENGTH.
    function setSupplyQueue(address[] calldata newQueue) external onlyAllocator {
        if (newQueue.length > MAX_QUEUE_LENGTH) revert MaxQueueLengthExceeded();
        for (uint256 i = 0; i < newQueue.length; i++) {
            if (venueCap[newQueue[i]] == 0) revert ZeroCapVenue(newQueue[i]);
        }
        supplyQueue = newQueue;
        emit SupplyQueueSet(msg.sender, newQueue);
    }

    /// @notice Reorder / prune the withdraw queue via an index permutation of
    ///         the current queue. SUPERSET INVARIANT: every current venue must
    ///         survive UNLESS it has cap==0 AND zero vault position (only fully
    ///         retired venues may be dropped). No duplicates.
    function updateWithdrawQueue(uint256[] calldata indexes) external onlyAllocator {
        uint256 oldLen = withdrawQueue.length;
        if (indexes.length > oldLen) revert MaxQueueLengthExceeded();

        bool[] memory seen = new bool[](oldLen);
        address[] memory newQueue = new address[](indexes.length);

        for (uint256 i = 0; i < indexes.length; i++) {
            uint256 idx = indexes[i];
            if (idx >= oldLen) revert UnknownVenue(address(0));
            if (seen[idx]) revert DuplicateVenue(withdrawQueue[idx]);
            seen[idx] = true;
            newQueue[i] = withdrawQueue[idx];
        }

        // Any dropped venue must be fully retired (cap==0, zero shares, and
        // zero recorded principal). A failed venue view is not proof of zero.
        for (uint256 i = 0; i < oldLen; i++) {
            if (seen[i]) continue;
            address venue = withdrawQueue[i];
            if (venueCap[venue] != 0) revert MissingVenue(venue);
            _delegateIncentives(abi.encodeCall(CuratorIncentiveFacet.requireVenueRetired, (venue)));
            _inWithdrawQueue[venue] = false;
        }

        withdrawQueue = newQueue;
        emit WithdrawQueueSet(msg.sender, newQueue);
    }

    // =================================================================
    // Role administration
    // =================================================================

    /// @notice During setup the temporary owner selects the initial curator.
    ///         Once that curator accepts, it owns the same two-step succession
    ///         flow independently of the owner and remains able to use it after
    ///         ownership has been permanently removed.
    function setCurator(address newCurator) external {
        if (curator == address(0)) {
            if (msg.sender != owner || owner == address(0)) revert NotOwner();
        } else if (msg.sender != curator) {
            revert NotCurator();
        }
        bool applied = abi.decode(_delegateIncentives(msg.data), (bool));
        if (!applied) return;
        curator = newCurator;
        emit CuratorSet(newCurator);
    }

    function acceptCurator() external {
        address next = abi.decode(_delegateIncentives(msg.data), (address));
        curator = next;
        emit CuratorSet(next);
    }

    /// @notice Revoke this vault's curator authority and all future incentive
    ///         or loss attribution. Historical fee buckets keep their payee.
    function renounceCurator() external onlyCurator {
        _delegateIncentives(msg.data);
        curator = address(0);
        emit CuratorSet(address(0));
    }

    function setGuardian(address newGuardian) external onlyOwner {
        guardian = newGuardian;
        emit GuardianSet(newGuardian);
    }

    function setIsAllocator(address allocator, bool enabled) external onlyOwner {
        isAllocator[allocator] = enabled;
        emit AllocatorSet(allocator, enabled);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        owner = newOwner;
        emit OwnerSet(newOwner);
    }

    /// @notice Permanently remove the temporary setup owner. The vault cannot
    ///         become factory-admissible until its Cdp wire is fixed and its
    ///         initial curator has completed the two-step acceptance flow.
    function renounceOwnership() external onlyOwner {
        if (!_isLiveCanonicalCdp(cdpContract)) revert CdpContractNotWired();
        Incentives.Layout storage s = Incentives.layout();
        if (curator == address(0) || !s.curatorConsented || s.curator != curator) {
            revert CuratorNotAccepted();
        }
        owner = address(0);
        emit OwnerSet(address(0));
    }

    function setBufferTargetWad(uint256 newTargetWad) external onlyCurator {
        if (newTargetWad > WAD) revert BufferTargetTooHigh();
        bufferTargetWad = newTargetWad;
        emit BufferTargetSet(newTargetWad);
    }

    /// @notice CS-3 ruling C5a — wire the Cdp. Owner-only, SET-ONCE: there is
    ///         no re-wire path, no owner drain path and no post-renounce mover.
    ///         This matches the protocol's set-once organ-wiring pattern.
    /// @dev    OWNER RULING 2026-09-07 made this the SINGLE wire carrying BOTH
    ///         roles. The companion `setLiquidationEngine(address)` is DELETED:
    ///         `repayUserDebt` BURNS A USER'S SHARES and sends CDT to
    ///         `msg.sender`, so any setter that ACCEPTS an engine address is an
    ///         operator-error surface on the only principal-theft primitive in
    ///         this change (HP-A19). Removing the parameter removes the error
    ///         class rather than mitigating it — the gate now derives the
    ///         engine live from `Cdp.liquidationEngine()` and follows a Cdp
    ///         re-wire automatically, where a stored copy would silently
    ///         authorize a stale address.
    ///
    ///         The poke role stays weak: it is only ever reached through a
    ///         gas-capped `try/catch`, so a wrong Cdp costs a wasted stipend and
    ///         a missed window settle — which charges MORE interest, not less.
    ///         Unset ⇒ the poke short-circuits AND the recall gate closes.
    function setCdpContract(address cdp) external onlyOwner {
        if (cdp == address(0)) revert ZeroAddress();
        if (cdpContract != address(0)) revert CdpContractAlreadyWired();
        if (!_isLiveCanonicalCdp(cdp)) revert CdpContractNotWired();
        cdpContract = cdp;
        emit CdpContractSet(cdp);
    }

    // =================================================================
    // CS-3 containment: carry coverage + LE recall
    // (ported from DeploymentVaultBase — docs/CS3-CONTAINMENT-DESIGN.md §7)
    // =================================================================

    /// @inheritdoc IDeployableVenue
    /// @notice CDT deliverable for `user` right now through the FULL conversion
    ///         path. Port of `DeploymentVaultBase.sol:488-493`, made
    ///         GAS-DEGRADING for the curator-vault fan-out (see below). Returns
    ///         0 (the LE's legitimate-skip path, never a ban) under read-only
    ///         reentrancy. It is a liquidity probe used by the LiquidationEngine
    ///         only; allocator principal, not this value, controls carry coverage.
    ///
    /// @dev GAS ASYMMETRY — the reason the liquidity walk below is bounded
    ///      rather than a plain loop. The DV answers this view over ONE venue; a
    ///      CuratorVault answers it over up to `MAX_QUEUE_LENGTH` wrappers. The
    ///      `LiquidationEngine._step1_5_venueRecall` probe allots only
    ///      `Cdp.VENUE_VIEW_GAS_LIMIT` (150k) and BANS the venue globally if
    ///      this view reverts or out-of-gases. The resulting 12-hour ban pauses
    ///      recall attempts but retains the pointer, binding, and coverage.
    ///      Weigh the two failure modes:
    ///
    ///        under-statement  ⇒ the LE recalls less than it could this round.
    ///                           Bounded, recoverable, and the LE balance-delta
    ///                           measures what it actually receives anyway, so
    ///                           the number was never trusted.
    ///        out-of-gas       ⇒ 12-hour global venue-address ban.
    ///                           Self-clearing, but delays recovery.
    ///
    ///      Those are wildly asymmetric, so this view ALWAYS prefers the
    ///      under-statement: `_liquidCdtBounded` checks `gasleft()` against
    ///      `VENUE_PROBE_GAS_FLOOR` before entering another probe and `break`s
    ///      early, and a partial sum is a valid conservative LOWER BOUND.
    ///
    /// @dev F3 (OWNER RULING 2026-09-07) — THE PER-USER TERM IS THE FLOW LEDGER,
    ///      NOT A POOLED CLAIM. This used to be
    ///      `min(_boundedClaim(shares), _liquidCdtBounded())`, i.e. a SECOND
    ///      gas-bounded `withdrawQueue` walk on top of the liquidity walk. Both
    ///      the claim walk and its `_boundedClaim` helper are DELETED with the
    ///      same ruling that made `coverageOf` a flow ledger (see below), and the
    ///      per-user bound is now `depositPrincipal[user]` — one SLOAD.
    ///
    ///      Why that is the right bound HERE, and not merely the cheap one. This
    ///      view is a PROBE, never an authority: `repayUserDebt` STEP 0
    ///      recomputes the true pooled claim from a fresh `totalAssets()` and
    ///      caps the ask at `min(amount, claim)` itself, and the LE measures its
    ///      own balance delta. This view should never revert or OOG;
    ///      `depositPrincipal` supplies a conservative per-user bound and is
    ///      nonzero exactly for an address that deposited and has not fully
    ///      exited. Direction of error: after gains
    ///      it UNDER-states (the safe side named above); after losses it
    ///      over-states, which costs nothing because STEP 0 re-caps at the real
    ///      claim before a single token moves. Senior protocol arrears are
    ///      deducted from the pool-wide liquidity quote first: exposing the
    ///      reserve here could produce a nonzero quote followed by a zero-value
    ///      repayment, which the LE correctly treats as venue failure.
    function retrievableCdt(address user) public view override returns (uint256) {
        if (_reentrancyGuardEntered()) return 0;
        uint256 principal = depositPrincipal[user];
        if (principal == 0) return 0;
        uint256 liquid = _liquidCdtBounded();
        uint256 arrears = _assetToCanonical(_feeLiabilities(), Math.Rounding.Floor);
        liquid = _zeroFloorSub(liquid, arrears);
        return principal < liquid ? principal : liquid;
    }

    /// @inheritdoc ICarryCoverage
    /// @notice Legacy observer surface exposing this vault's per-user
    ///         cost-basis ledger. Carry interest no longer reads this value:
    ///         `CuratorAllocator.principalOf(user, vault)` is the sole amount
    ///         authority, reached through Cdp's allocator-authenticated binding.
    /// @dev The ledger remains useful to bound liquidation liquidity. Realized
    ///      exits debit it pro rata by shares; unrealized venue marks are not
    ///      included. Read-only reentrancy returns zero for this observer.
    function coverageOf(address user) public view override returns (uint256) {
        if (_reentrancyGuardEntered()) return 0;
        return depositPrincipal[user];
    }

    /// @dev CDT the vault could deliver right now, pool-wide. Port of
    ///      `DeploymentVaultBase._liquidCdt` (:513-537) onto CuratorVault
    ///      primitives: the DV's `idleLedger + _venueLiquidSafe()` (one venue)
    ///      becomes idle + Σ withdrawQueue `maxWithdraw` (each already
    ///      try/catch-degraded to 0), plus the CDT buffer on a CDT instance —
    ///      exactly the DV's two cases.
    ///
    ///      GAS-BOUNDED, private, and used ONLY by `retrievableCdt` (see the
    ///      asymmetry note there). It deliberately does NOT call
    ///      `_instantLiquidity()`, which is on the redemption/withdraw path and
    ///      must stay exact: the early-exit lives here instead. Two floors:
    ///        - `VENUE_PROBE_GAS_FLOOR` before each venue probe. A wrapper's
    ///          `maxWithdraw` can itself cascade into ITS venue view, so one
    ///          probe is the expensive unit and the floor is sized to cover a
    ///          worst-case probe PLUS the Transmuter tail below.
    ///        - `TRANSMUTER_TAIL_GAS_FLOOR` before the four Transmuter reads on
    ///          a paired instance. Falling below it returns `cdtBufferLedger`
    ///          alone — the already-converted CDT is deliverable with no
    ///          external call at all, so it is the free conservative floor.
    function _liquidCdtBounded() private view returns (uint256) {
        address[] memory venues = withdrawQueue;
        return CuratorIncentiveFacet(Incentives.layout().facet)
            .liquidCdtBounded(
                venues,
                address(this),
                idleLedger,
                cdtBufferLedger,
                _isCdtVault(),
                address(drawTracker),
                address(cdt),
                _pairedDecimals()
            );
    }

    /// @inheritdoc IDeployableVenue
    /// @notice LE-only recall (port of `DeploymentVaultBase.repayUserDebt`,
    ///         :546-633): best-effort, revert-free, swap-free (Transmuter
    ///         conversion only), balance-delta measured everywhere. The LE
    ///         measures its own delta and does not trust the return value.
    // REENTRANCY: guarded DESPITE onlyLiquidationEngine — this function calls
    // untrusted external code (venue wrappers, transmuter) mid-body, and the LE
    // invokes it via gas-metered try/catch, so a guard revert degrades to a
    // venue ban, never a cascade deadlock (Phase N.0 carve-out inapplicable).
    function repayUserDebt(address user, uint256 amount)
        external
        override
        onlyLiquidationEngine
        nonReentrant
        returns (uint256 sent)
    {
        // [STEP 0 — F2: the ONE AND ONLY `withdrawQueue` walk on the mandatory
        //          path, taken HERE, before any mutation, while the LE's whole
        //          1.2m `VENUE_CALL_GAS_LIMIT` is still available. `taPre` then
        //          serves BOTH consumers: the claim cap below and the burn basis
        //          in STEP 3. The pre-fix code walked the queue twice, late —
        //          once via `convertToAssets` here and once via `_venueTotal()`
        //          in the tail — after `_pullForWithdraw` and the Transmuter
        //          conversion had already burned most of the frame, protected by
        //          a reserve constant ported from a ONE-venue DeploymentVault.
        //
        //          `claim` is `ERC4626._convertToAssets(shares, Floor)` written
        //          out term for term (OZ ERC4626.sol: `shares.mulDiv(
        //          totalAssets() + 1, totalSupply() + 10 ** _decimalsOffset(),
        //          rounding)`) over the already-taken `taPre`, so it is
        //          bit-identical to `convertToAssets(balanceOf(user))` and costs
        //          no second walk.
        //
        //          The ask is capped at the user's OWN pooled claim, so a recall
        //          can never reach another depositor's shares (HP-A19
        //          structural mitigation).]
        uint256 taPre = totalAssets();
        uint256 supply = totalSupply();
        uint256 sharesBefore = balanceOf(user);
        uint256 claim = sharesBefore.mulDiv(taPre + 1, supply + 10 ** _decimalsOffset(), Math.Rounding.Floor);
        uint256 canonicalClaim = _assetToCanonical(claim, Math.Rounding.Floor);
        uint256 target = amount < canonicalClaim ? amount : canonicalClaim;
        // `target > 0` already implies `taPre > 0` (a zero-asset vault floors
        // every claim to 0 under the virtual-share offset); the explicit guard
        // is here because a division-by-zero revert on this path is not a
        // failed recall, it is a 12-hour operational venue-address ban.
        if (target == 0 || taPre == 0) return 0;

        // [STEP 1: serve from the pre-converted CDT buffer.]
        uint256 bufferAssetsBefore = _canonicalToAsset(cdtBufferLedger, Math.Rounding.Floor);
        uint256 fromBuffer = target < cdtBufferLedger ? target : cdtBufferLedger;
        uint256 valueSpent = fromBuffer;

        // [STEP 2: gather deposit token (idle first, then the withdrawQueue)
        //          and convert if this is a paired-asset instance.]
        uint256 stillNeeded = target - fromBuffer;
        uint256 cdtFromConversion = 0;
        uint256 gathered;
        if (stillNeeded != 0 && (_isCdtVault() || address(drawTracker).code.length != 0)) {
            uint256 neededAssets = _canonicalToAsset(stillNeeded, Math.Rounding.Ceil);
            if (idleLedger < neededAssets && gasleft() > REPAY_RESERVE_GAS) {
                // Queue walk with reserve gas. `_pullForWithdraw` already
                // try/catches each venue so no venue revert bubbles, but the
                // gas cap is still load-bearing: an OOG inside a child call
                // burns 63/64 of the remaining gas, and without the external
                // shim there would be nothing left to burn shares and deliver.
                try this.extRecallPull{gas: gasleft() - REPAY_RESERVE_GAS}(neededAssets) {} catch {}
            }
            gathered = neededAssets < idleLedger ? neededAssets : idleLedger;
            if (_isCdtVault()) {
                // asset() == cdt: the gathered deposit token IS CDT, no
                // conversion path and no usage fee.
                idleLedger -= gathered;
                cdtFromConversion = gathered;
                valueSpent += gathered;
            } else if (gathered != 0) {
                // Paired liquidation recall is an authenticated, fee-free
                // close of the vault's live Transmuter exposure. Retire the
                // smaller of actual gathered value and live exposure; convert
                // any unencumbered remainder through the dedicated recall path
                // without changing exposure. Do not catch either call: a later
                // conversion, Registry sync, share burn, or delivery failure
                // must roll the earlier retirement back atomically.
                uint256 preCdt = cdt.balanceOf(address(this));
                IERC20 a = IERC20(asset());
                uint256 preAsset = a.balanceOf(address(this));
                a.forceApprove(address(drawTracker), gathered);
                uint256 liveExposure = drawTracker.liveVaultExposure(address(this));
                uint256 gatheredValue = _assetToCanonical(gathered, Math.Rounding.Floor);
                uint256 retiredValue = gatheredValue < liveExposure ? gatheredValue : liveExposure;
                uint256 retiredNative = _canonicalToAsset(retiredValue, Math.Rounding.Floor);
                if (retiredNative != 0) drawTracker.retireForVault(retiredNative);
                uint256 recallNative = gathered - retiredNative;
                if (recallNative != 0) drawTracker.convertRecallForVault(recallNative);
                gathered = preAsset - a.balanceOf(address(this));
                idleLedger -= gathered;
                cdtFromConversion = cdt.balanceOf(address(this)) - preCdt;
                uint256 excessCdt = cdtFromConversion > stillNeeded ? cdtFromConversion - stillNeeded : 0;
                if (excessCdt != 0) {
                    cdtFromConversion -= excessCdt;
                    cdtBufferLedger += excessCdt;
                }
                valueSpent += gatheredValue - excessCdt;
                a.forceApprove(address(drawTracker), 0);
            }
        }

        sent = fromBuffer + cdtFromConversion;
        if (sent == 0) return 0;

        // [STEP 3: burn the user's shares for the VALUE consumed (buffer at 1:1
        //          + deposit token spent — the conversion fee is the liquidated
        //          user's cost), rounding UP, capped at balance.]
        cdtBufferLedger -= fromBuffer;
        // F2: no queue walk here. `taPre` from STEP 0 IS the pre-deduction
        // basis, so the old `idleLedger + cdtBufferLedger + _venueTotal() +
        // valueSpent` reconstruction is DELETED rather than re-derived — and it
        // was never exactly equal to `taPre` anyway, because a `_pullForWithdraw`
        // that loses value to venue exit slippage makes the reconstruction read
        // LOW, which inflates `burn`.
        uint256 nativeSpent = gathered + bufferAssetsBefore
            - _canonicalToAsset(cdtBufferLedger, Math.Rounding.Floor);
        uint256 burn = nativeSpent.mulDiv(supply, taPre, Math.Rounding.Ceil);
        if (burn > sharesBefore) burn = sharesBefore;
        ICuratorAllocatorBurn(registry.curatorAllocator()).onSharesBurned(user, burn, valueSpent);
        _burn(user, burn);

        // [STEP 3b — R3.]
        // CS-1: an LE recall DOES consume the user's principal, and it consumes
        // it PRO RATA BY THE SHARES JUST BURNED — the same rule every other exit
        // path uses (see `_debitPrincipalProRata`). R3 survives the change and
        // is now structural rather than a choice of subtrahend: the burn basis
        // is the full paired `valueSpent`. Authenticated liquidation recall is
        // fee-free, and the principal debit follows the resulting share count
        // exactly. Debiting delivered `sent` would become incorrect if
        // conversion rounding ever diverged from paired value, while debiting
        // `valueSpent` directly would have been the
        // subtract-by-assets defect. Cost basis and share ledger stay consistent
        // by construction, and a full burn (`burn == sharesBefore`) zeroes the
        // principal exactly.
        _debitPrincipalProRata(user, burn, sharesBefore);

        // CuratorVault-only (no DV analogue — the DV has no profit baseline):
        // a recall is economically a withdrawal, not a curator loss, so lower
        // the HP-30 gain baseline by exactly what left the vault. Same
        // treatment `_withdraw` gives an ordinary exit; without it the next
        // `settleProtocolPayment` would read `gain == 0` until the vault
        // re-earned the recalled principal and the protocol leg would be
        // silently under-collected.
        _baselineSub(nativeSpent);

        // [STEP 4: deliver CDT to the LE (msg.sender), which balance-delta
        //          measures on its side. CDT is protocol-minted, hook-free.]
        cdt.safeTransfer(msg.sender, sent);
        emit RecallServed(user, amount, sent);
        _checkHeldLedgers();
    }

    /// @dev External self-call shim so the withdrawQueue walk can be gas-capped
    ///      inside `repayUserDebt` (port of
    ///      `DeploymentVaultBase.extRecallVenueWithdraw`, :637-641).
    ///      `_pullForWithdraw` credits `idleLedger` itself; on revert the whole
    ///      shim's state changes roll back and the recall serves buffer only.
    function extRecallPull(uint256 amount) external {
        if (msg.sender != address(this)) revert UnauthorizedInternalCaller();
        _pullForWithdraw(amount);
    }

    // =================================================================
    // Internal helpers
    // =================================================================

    /// @dev CS-1 cost-basis debit on an EXIT. PURE PRO-RATA BY SHARES, rounded
    ///      UP. Replaces the ported `_reducePrincipal(user, assets)`
    ///      subtract-by-ASSETS shape (`DeploymentVaultBase.sol:1078-1081`),
    ///      which is a live defect one layer up.
    ///
    ///      WHY SUBTRACT-BY-ASSETS IS WRONG. A CuratorVault share price moves;
    ///      the DeploymentVault's cost basis was written when assets and shares
    ///      were interchangeable. Under a LOSS an exit returns fewer assets than
    ///      the fraction of principal it retires, so debiting the assets figure
    ///      leaves principal high — the FREE side. Deposit 100 (principal 100,
    ///      shares 100), the vault halves, redeem all 100 shares for 50 assets:
    ///      subtract-by-assets leaves `depositPrincipal == 50` on an EMPTIED
    ///      position, i.e. residual coverage backed by nothing.
    ///
    ///      WHY NOT `min(assets, proRata)`. That is the same defect wearing a
    ///      cap (see the sibling lane's `CuratorAllocator.sol:318`): under loss
    ///      the `min` selects the ASSETS term, so principal-per-share ratchets
    ///      UPWARD without bound across repeated loss-exits (1.0 -> 1.5 -> 2.5).
    ///      There is no `min` against an assets term here, by design.
    ///
    ///      TWO PROPERTIES THIS GUARANTEES:
    ///        1. `sharesBurned == sharesBefore` (full exit) debits EXACTLY
    ///           `principal`, so an emptied position always lands on 0 — no
    ///           residue. The explicit branch makes that structural rather than
    ///           a consequence of `Ceil` arithmetic.
    ///        2. Rounding is `Ceil`, so principal errs LOW and many small exits
    ///           drain it slightly FAST. That is the CHARGE side. `Floor` would
    ///           leave principal high, which is the free side this codebase
    ///           refuses.
    function _debitPrincipalProRata(address user, uint256 sharesBurned, uint256 sharesBefore) internal {
        if (sharesBurned == 0 || sharesBefore == 0) return;
        uint256 principal = depositPrincipal[user];
        if (principal == 0) return;
        if (sharesBurned >= sharesBefore) {
            depositPrincipal[user] = 0;
            return;
        }
        uint256 debit = principal.mulDiv(sharesBurned, sharesBefore, Math.Rounding.Ceil);
        depositPrincipal[user] = debit < principal ? principal - debit : 0;
    }

    /// @dev R4: settle `owner_`'s covered-interest window at the pre-withdraw
    ///      coverage, automatically and for free. Port of
    ///      `DeploymentVaultBase._pokeCoverageAccrual` (:1061-1076).
    ///
    ///      BEST-EFFORT ONLY. Every failure mode degrades to exactly today's
    ///      behavior (the charge side), never to a blocked withdrawal:
    ///        - `cdpContract` unset or code-less (unit fixtures stub it with an
    ///          EOA): skipped up front. Required — Solidity's extcodesize
    ///          precheck on a value-returning call to a code-less address
    ///          reverts in THIS contract, where `try/catch` cannot catch it.
    ///        - not stamped for this vault (`positionId == 0`): skipped, so a
    ///          non-participant pays no extra gas.
    ///        - stamp read reverts / accrue reverts / accrue OOGs: swallowed.
    function _isCdtVault() internal view returns (bool) {
        return asset() == address(cdt);
    }

    /// @dev Walk supplyQueue depositing min(headroom, remaining) into each
    ///      venue; try/catch skip a reverting/banned venue. Returns the total
    ///      deployed (idle is debited by exactly this).
    function _supplyToQueue(uint256 assets, uint256 managedBasis) internal returns (uint256 deployed) {
        uint256 remaining = assets < idleLedger ? assets : idleLedger;
        deployed = abi.decode(
            _delegateIncentives(
                abi.encodeCall(CuratorIncentiveFacet.supplyToQueue, (remaining, asset(), managedBasis))
            ),
            (uint256)
        );
        if (deployed > remaining) revert HeldLedgerMismatch(deployed, remaining);
        idleLedger -= deployed;
    }

    /// @dev Ensure idle holds at least `assets` by pulling the shortfall from
    ///      the withdrawQueue (best-effort, try/catch skip).
    function _pullForWithdraw(uint256 assets) internal {
        if (idleLedger >= assets) return;
        _drainQueueInto(assets - idleLedger);
    }

    /// @dev Position value in `venue`, deposit-asset units. Conservative 0 on
    ///      a reverting wrapper view. The `code.length` pre-check is
    ///      LOAD-BEARING: under solc 0.8.28/via_ir a staticcall to a code-less
    ///      address returns success with empty returndata and the compiler's
    ///      "non-contract" guard then reverts OUTSIDE this try/catch — so a
    ///      code-less queue entry would otherwise brick `totalAssets` (and
    ///      thus every deposit/withdraw). No gas cap: the walk must not
    ///      false-fail.
    function _venueAssets(address venue) internal view returns (uint256) {
        return CuratorIncentiveFacet(Incentives.layout().facet).venueAssets(venue, address(this));
    }

    function _requireNoVenuePositions() private {
        address[] memory venues = withdrawQueue;
        _delegateIncentives(abi.encodeCall(CuratorIncentiveFacet.requireNoVenuePositions, (venues)));
    }

    function _venueMaxWithdraw(address venue) internal view returns (uint256) {
        return CuratorIncentiveFacet(Incentives.layout().facet).venueMaxWithdraw(venue, address(this));
    }

    /// @dev Deposit `amount` deposit-asset into `venue`; measured by our own
    ///      asset-balance delta (a partial/refused accept must not desync the
    ///      ledger). Returns the amount actually deployed.
    function _supplyToVenue(address venue, uint256 amount, uint256 managedBasis) internal returns (uint256 supplied) {
        if (amount == 0) return 0;
        if (venue.code.length == 0) return 0; // non-contract guard (see _venueAssets)
        (bool ok, bytes memory ret) = _tryDelegateIncentives(
            abi.encodeCall(CuratorIncentiveFacet.measuredSupply, (venue, amount, asset(), managedBasis))
        );
        if (!ok) return 0;
        supplied = abi.decode(ret, (uint256));
    }

    /// @dev Withdraw up to `amount` deposit-asset from `venue` into the vault;
    ///      measured by asset-balance delta. Best-effort (try/catch skip).
    function _withdrawFromVenue(address venue, uint256 amount) internal returns (uint256 got) {
        if (amount == 0) return 0;
        uint256 max = _venueMaxWithdraw(venue);
        uint256 amt = amount < max ? amount : max;
        uint256 managedBasis = _managedBasis();
        // The delegate subcall makes our measured pre/withdraw/post sequence atomic.
        // If either balance view fails after a successful venue withdrawal, the
        // child frame rolls the withdrawal back and this best-effort path skips
        // the venue; slashing never trusts a venue-returned shares value.
        (bool ok, bytes memory ret) = max == 0
            ? _tryDelegateIncentives(
                abi.encodeCall(CuratorIncentiveFacet.measuredRedeemWorthless, (venue, asset(), managedBasis, false))
            )
            : _tryDelegateIncentives(
                abi.encodeCall(CuratorIncentiveFacet.measuredWithdraw, (venue, amt, asset(), managedBasis, false))
            );
        if (!ok) return 0;
        got = abi.decode(ret, (uint256));
    }

    /// @dev idle + Σ venue instant maxWithdraw (+ CDT buffer on a CDT vault).
    function _instantLiquidity() internal view returns (uint256) {
        uint256 liq = idleLedger;
        if (_isCdtVault()) liq += cdtBufferLedger;
        address[] memory venues = withdrawQueue;
        return liq + CuratorIncentiveFacet(Incentives.layout().facet).venueInstantLiquidity(venues, address(this));
    }

    function _zeroFloorSub(uint256 a, uint256 b) internal pure returns (uint256) {
        return a > b ? a - b : 0;
    }

    function _pairedDecimals() private view returns (uint8) {
        return Incentives.layout().pairedDecimals;
    }

    function _assetToCanonical(uint256 amount, Math.Rounding rounding) private view returns (uint256) {
        return DecimalNormalizer.toCanonical(amount, _pairedDecimals(), rounding);
    }

    function _canonicalToAsset(uint256 amount, Math.Rounding rounding) private view returns (uint256) {
        return DecimalNormalizer.fromCanonical(amount, _pairedDecimals(), rounding);
    }

    function _managedBasis() private view returns (uint256) {
        return _canonicalToAsset(
            ICuratorTrackedAumView(address(registry)).trackedAum(address(this)), Math.Rounding.Floor
        );
    }

    function _baselineAdd(uint256 amount) internal {
        lastSettledAssets += amount;
    }

    function _baselineSub(uint256 amount) internal {
        lastSettledAssets = _zeroFloorSub(lastSettledAssets, amount);
    }
}
