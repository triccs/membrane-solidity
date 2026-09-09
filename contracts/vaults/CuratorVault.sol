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

/// @dev Minimal seam to the Transmuter's PUBLIC transmute path (M2 residual,
///      OWNER RULING 2026-07-21). The vault's `drawTracker` address IS the
///      Transmuter (contracts/Transmuter.sol:1555). A non-CDT vault force-
///      converts its deposit-asset protocol payment into CDT here before
///      hand-off; `cdtIn=false` is the open (paired→CDT) direction and carries
///      the HP-13 utilization fee, which reduces the received CDT — the
///      intended "reduced margin" penalty for paying in a non-CDT asset.
interface ITransmuteSwap {
    function transmute(bool cdtIn, uint256 amount, address recipient) external returns (uint256 received, uint256 fee);
}

/// @dev The redemption engine declares the asset the lane serves (USDC). The
///      vault reads it from the verified engine caller so redemptions always
///      settle in USDC regardless of the vault's own deposit asset (G9).
interface IRedemptionServedAsset {
    function servedAsset() external view returns (address);
}

/// @dev Minimal seam to the Transmuter's LIVE paired→CDT liquidity bounds,
///      needed by `_liquidCdtBounded` (CS-3, docs/CS3-CONTAINMENT-DESIGN.md
///      §7) so `retrievableCdt` never over-promises the LiquidationEngine on a
///      paired-asset instance. The vault's `drawTracker` address IS the
///      Transmuter (contracts/Transmuter.sol:1555), the same address the
///      `ITransmuteSwap` seam above points at; these three views are simply not
///      on `ITransmuterDrawTracker`. Mirrors `DeploymentVaultBase`'s
///      `ITransmuterVaultView` (:23-30) minus `transmute`, which
///      `ITransmuteSwap` already covers here.
interface ITransmuterLiquidityView {
    function seniorRefillEscrow() external view returns (uint256);
    function cumulativePairedDeposited() external view returns (uint256);
    function cumulativePairedSwappedIn() external view returns (uint256);
}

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

    /// @dev CS-3: gas cap on every external VIEW probe fired from a coverage /
    ///      recall path (the Cdp coverage stamp). Ported from
    ///      `DeploymentVaultBase.EXT_VIEW_GAS`.
    uint256 internal constant EXT_VIEW_GAS = 40_000;
    /// @dev CS-3: gas reserved for our own bookkeeping after the best-effort
    ///      venue gather inside `repayUserDebt`, so the recall always has room
    ///      to burn shares, transfer CDT and re-check the ledgers inside
    ///      `LiquidationEngine.VENUE_CALL_GAS_LIMIT` (500k).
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
    ///      reverts, and `Cdp.markVenueLiquidationFailed` deletes the coverage
    ///      stamp and applies a 24h global ban keyed on venue address with no
    ///      un-ban path — for the single shared coverage venue of every carry
    ///      borrower. Too HIGH and `extRecallPull` gathers less, so the LE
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
    ///      global venue ban and releases the coverage stamp).
    ///
    ///      SIZING. The expensive unit is one probe, not one loop iteration: a
    ///      queue entry is a DeploymentVault wrapper whose `maxWithdraw` /
    ///      `convertToAssets` cascades into ITS OWN venue view, itself capped at
    ///      `DeploymentVaultBase.EXT_VIEW_GAS` (40k), plus the cold-account and
    ///      `code.length` costs on our side — call it ~50k worst case. The floor
    ///      must also leave room for the `TRANSMUTER_TAIL_GAS_FLOOR` tail that
    ///      may follow the loop, so: 50k probe + 25k tail = 75k. Under the LE's
    ///      150k envelope this yields a partial (conservative) figure instead of
    ///      a ban; under an uncapped caller — `Cdp.registerDeploymentVenue`
    ///      STEP 4 forwards all remaining gas — it never binds and the full
    ///      exact figure is returned.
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
    // value-moving and authenticated PointsSystem/registry calls so custody and
    // protocol-first arrears ordering stay in one audited boundary. Registry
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
    error CuratorFeeTooHigh();
    error NotLiquidationEngine();
    error OnlySelf();
    error CdpContractAlreadyWired();
    error PendingCuratorLoss();

    // =================================================================
    // Modifiers
    // =================================================================

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyCurator() {
        if (msg.sender != curator && msg.sender != owner) revert NotCurator();
        _;
    }

    modifier onlyAllocator() {
        if (!isAllocator[msg.sender] && msg.sender != curator && msg.sender != owner) {
            revert NotAllocator();
        }
        _;
    }

    /// @dev CS-3 ruling C5: `repayUserDebt` burns a user's shares and sends CDT
    ///      to `msg.sender`, so the caller gate is the sharp edge of this whole
    ///      change (HP-A19). OWNER RULING 2026-09-07 removed the stored address
    ///      and its setter entirely: the gate READS LIVE from the Cdp. It cannot
    ///      be mis-typed, it cannot drift if the Cdp re-wires, and there is no
    ///      "wire the LE after the Cdp" ordering to get wrong. `cdpContract`
    ///      unset ⇒ resolves to `address(0)` ⇒ every call reverts (fail-safe).
    modifier onlyLiquidationEngine() {
        if (msg.sender != _liquidationEngine()) revert NotLiquidationEngine();
        _;
    }

    /// @notice The ONLY address permitted to call `repayUserDebt`, derived live
    ///         from `Cdp.liquidationEngine()`. Public so a deploy-conformance
    ///         `require` can prove the derivation end to end rather than
    ///         trusting a stored copy.
    function liquidationEngine() public view returns (address) {
        return _liquidationEngine();
    }

    function _liquidationEngine() internal view returns (address) {
        address cdpAddr = cdpContract;
        // Code-less guard: Solidity's extcodesize precheck on a value-returning
        // call to a code-less address reverts HERE, where nothing can catch it.
        if (cdpAddr == address(0) || cdpAddr.code.length == 0) return address(0);
        try ICdpLiquidationEngine(cdpAddr).liquidationEngine{gas: EXT_VIEW_GAS}() returns (address le) {
            return le;
        } catch {
            return address(0); // unreadable Cdp ⇒ un-recallable, never open
        }
    }

    /// @dev R4 coverage auto-poke. Settles the owner's covered interest window
    ///      at the CURRENT (pre-withdraw) coverage before the withdraw shrinks
    ///      it. `Cdp._accruePosition` clamps with
    ///      `cov = min(covNow, p.coveredAtLastAccrual)` (Cdp.sol:4140), so a
    ///      coverage drop mid-window retro-charges the ENTIRE window at the
    ///      reduced figure; poking first settles the window at the real
    ///      coverage.
    ///
    ///      Why it must run OUTSIDE `nonReentrant`: `coverageOf` returns 0 while
    ///      this vault's guard is entered (read-only-reentrancy charge-side
    ///      fallback, see `coverageOf` below). A poke fired from inside the
    ///      guard would therefore report ZERO coverage and stamp
    ///      `coveredAtLastAccrual = 0` — strictly WORSE than doing nothing.
    ///      On CuratorVault the guard sits on the INTERNAL `_deposit`/`_withdraw`
    ///      overrides, not on the public entrypoints, so this modifier is
    ///      declared on the PUBLIC `withdraw`/`redeem` overrides (which then call
    ///      `super`) rather than alongside `nonReentrant`. Deposits are not
    ///      poked: they never shrink coverage.
    ///
    ///      Reentrancy: safe. The callee is `cdpContract`, wired set-once by the
    ///      owner (never user-supplied), and `Cdp.accrue` is itself
    ///      `nonReentrant`. Everything reachable from it is either a `view`
    ///      (STATICCALL — factory `canonicalVenue`, venue `coverageOf`,
    ///      SystemDiscounts, Oracle: cannot write state, cannot move tokens) or
    ///      the single non-view `Debt.recordAccruedInterest`, which is `onlyCdp`
    ///      and makes no further external calls. No path re-enters this vault
    ///      mutably. And because the poke is the FIRST statement of the call, no
    ///      vault state has been read or cached yet, so even a hypothetical
    ///      re-entry has no stale value to exploit — every read below happens
    ///      afterwards, under the guard.
    modifier pokeCoverageAccrual(address owner_) {
        _tryDelegateIncentives(abi.encodeCall(CuratorIncentiveFacet.pokeCoverage, (cdpContract, owner_)));
        _;
    }

    modifier onlyRedemptionEngine() {
        // G1: the engine is read from the registry (single source of truth), so
        // every listed vault is redemption-wired by construction — no per-vault
        // setter to forget, no way to opt out of redemption/slashing.
        address engine = registry.redemptionEngine();
        if (msg.sender != engine || engine == address(0)) {
            revert NotRedemptionEngine();
        }
        _;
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

    constructor(CoreParams memory p) ERC20(p.name, p.symbol) ERC4626(IERC20(p.asset)) {
        if (
            p.owner == address(0) || p.asset == address(0) || p.cdt == address(0) || p.registry == address(0)
                || p.revenueDistributor == address(0)
        ) revert ZeroAddress();
        // USDC instances need the draw-tracker seam for buffer re-conversion.
        if (p.asset != p.cdt && p.drawTracker == address(0)) revert ZeroAddress();
        if (p.timelock < MIN_TIMELOCK || p.timelock > MAX_TIMELOCK) revert TimelockOutOfBounds();
        if (p.bufferTargetWad > WAD) revert BufferTargetTooHigh();

        owner = p.owner;
        cdt = IERC20(p.cdt);
        registry = ICuratorRegistry(p.registry);
        drawTracker = ITransmuterDrawTracker(p.drawTracker);
        revenueDistributor = p.revenueDistributor;
        timelock = p.timelock;
        bufferTargetWad = p.bufferTargetWad;
        Incentives.layout().facet = address(new CuratorIncentiveFacet());
        _delegateIncentives(abi.encodeCall(CuratorIncentiveFacet.initialize, ()));

        emit OwnerSet(p.owner);
        emit BufferTargetSet(p.bufferTargetWad);
    }

    // =================================================================
    // ERC-4626 identity: virtual-shares defense, non-transferable shares
    // =================================================================

    function _decimalsOffset() internal pure override returns (uint8) {
        return DECIMALS_OFFSET;
    }

    /// @dev Mint/burn only — shares are non-transferable (house rule).
    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) revert SharesNotTransferable();
        address c = curator;
        if (c != address(0) && (from == c || to == c)) {
            uint256 held = balanceOf(c);
            uint256 heldAfter = from == c ? held - value : held + value;
            _delegateIncentives(abi.encodeCall(CuratorIncentiveFacet.checkpointSkin, (held, heldAfter)));
        }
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
        return _zeroFloorSub(_grossAssets(), owedProtocol);
    }

    /// @dev Physical pooled assets before the senior arrears liability. Keep
    ///      this separate from the ERC-4626 value boundary: settlement needs
    ///      to move the physical assets, while share conversions must see only
    ///      the residual that belongs to shareholders.
    function _grossAssets() internal view returns (uint256) {
        return idleLedger + cdtBufferLedger + _venueTotal();
    }

    /// @dev F3: the COMPLETE `Σ withdrawQueue` valuation, unbounded by design —
    ///      this is the money path and must stay exact. `_refreshVenueTotal`
    ///      caches it for `coverageOf`'s conservative degrade.
    function _venueTotal() internal view returns (uint256 sum) {
        uint256 len = withdrawQueue.length;
        for (uint256 i = 0; i < len; i++) {
            sum += _venueAssets(withdrawQueue[i]);
        }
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
        depositPrincipal[receiver] += assets;
        // Registry AUM is credited by CuratorAllocator only after this deposit
        // returns, so include the in-flight principal in any supply-loss basis.
        _supplyToQueue(assets, ICuratorTrackedAumView(address(registry)).trackedAum(address(this)) + assets);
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
        uint256 buffered = idleLedger + cdtBufferLedger;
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
    function _checkHeldLedgers() internal view {
        uint256 cdtHeld = cdt.balanceOf(address(this));
        uint256 assetHeld = IERC20(asset()).balanceOf(address(this));
        uint256 tracked = idleLedger + Incentives.layout().feeBufferLedger;
        if (_isCdtVault()) {
            tracked += cdtBufferLedger;
            if (cdtHeld < tracked) revert HeldLedgerMismatch(cdtHeld, tracked);
        } else {
            if (cdtHeld < cdtBufferLedger) revert HeldLedgerMismatch(cdtHeld, cdtBufferLedger);
            if (assetHeld < tracked) revert HeldLedgerMismatch(assetHeld, tracked);
        }
    }

    /// @notice Deposits fail closed while physical assets do not fully reserve
    ///         recognized protocol arrears. Otherwise new principal would fill
    ///         the old deficit before acquiring any ERC-4626 share value.
    function maxDeposit(address) public view override(ERC4626) returns (uint256) {
        if (Incentives.layout().pendingLoss != 0) return 0;
        uint256 arrears = owedProtocol;
        if (arrears != 0 && _grossAssets() < arrears) return 0;
        return type(uint256).max;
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
        uint256 idleBefore = idleLedger;
        _clearPendingLoss();
        // The loss-realizing redeemer receives the fee buffer consumed by the
        // same pull; otherwise the recovery would accrue only to those who
        // stayed after the impaired shares were retired.
        assets += idleLedger - idleBefore;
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
                uint256 supplied =
                    _supplyToVenue(venue, want, ICuratorTrackedAumView(address(registry)).trackedAum(address(this)));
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
        if (gain == 0 && arrears == 0) return 0;

        // Owner ruling 2026-09-08: unused allowance carries forward. Consume
        // the full recognized protocol leg now, before liquidity gathering;
        // any unpaid portion becomes owedProtocol and cannot be charged twice.
        // A downstream revert rolls this registry write back atomically.
        uint256 windowPay = allowance < gain ? allowance : gain;
        if (windowPay != 0) registry.consumeAprAllowance(address(this), windowPay);
        // HP-2 three-way split (docs/CARRY-SPINE-DESIGN.md §3): the curator's
        // declared cut of the SAME realized gain, capped so protocol + curator
        // never exceed it. The residual stays in the vault backing share price
        // — the user cut. An unset curator (address 0) earns nothing rather
        // than bricking this permissionless settle with a transfer-to-zero.
        // The cap is against THIS window's protocol leg only: arrears are a
        // prior window's obligation and must not shrink the curator's cap
        // (they take priority in the settlement order below instead).
        uint256 curatorPay = curator == address(0) ? 0 : gain.mulDiv(Incentives.layout().curatorFeeWad, WAD);
        if (curatorPay > gain - windowPay) curatorPay = gain - windowPay;
        // R11: arrears ride at the FRONT of the protocol leg, so the
        // protocol-first `min()` below pays them ahead of this window's
        // protocol payment and ahead of any curator comp.
        uint256 protocolPay = arrears + windowPay;
        if (protocolPay == 0 && curatorPay == 0) {
            // Nothing owed: the gain is now recognized.
            lastSettledAssets = ta;
            return 0;
        }

        // Gather both legs into idle (realized ⇒ withdrawable). Partial if
        // instant liquidity is short — PROTOCOL FIRST: the ranking teeth
        // (HP-38c) are never shorted in favor of curator comp.
        _pullForWithdraw(protocolPay + curatorPay);
        uint256 avail = protocolPay + curatorPay < idleLedger ? protocolPay + curatorPay : idleLedger;
        uint256 actual = protocolPay < avail ? protocolPay : avail;
        uint256 curatorActual = avail - actual;

        // [R11: record the un-gathered remainder instead of forgiving it.
        //  `owedProtocol_new = (arrears + windowPay) - actual` telescopes to
        //  `Σ windowPay - Σ actual`, i.e. the running unpaid balance.]
        uint256 newOwed = protocolPay - actual;
        if (newOwed != arrears) {
            if (newOwed > arrears) {
                emit ProtocolPaymentOwed(newOwed - arrears, newOwed);
            } else {
                emit ProtocolArrearsPaid(arrears - newOwed, newOwed);
            }
            owedProtocol = newOwed;
        }
        // [/R11]

        if (actual > 0) {
            idleLedger -= actual;
            if (_isCdtVault()) {
                // The gathered asset IS CDT — hand off + record directly
                // (master's existing recordPayment API, unchanged).
                cdt.safeTransfer(revenueDistributor, actual);
                registry.recordPayment(address(this), actual);
                paidCdt = actual;
            } else {
                // Force-convert deposit-asset → CDT (public transmute path).
                IERC20 a = IERC20(asset());
                a.forceApprove(address(drawTracker), actual);
                (uint256 cdtReceived,) = ITransmuteSwap(address(drawTracker)).transmute(false, actual, address(this));
                a.forceApprove(address(drawTracker), 0);
                cdt.safeTransfer(revenueDistributor, cdtReceived);
                registry.recordPayment(address(this), cdtReceived);
                paidCdt = cdtReceived;
            }
        }

        // A venue pull above may have retired principal at a realized loss.
        // Slash/forfeit/absorb that durable batch before creating any new fee
        // claim. Failure does not revert protocol/arrears settlement; it simply
        // leaves this window's curator amount in shareholder backing.
        if (incentivesReady && Incentives.layout().pendingLoss != 0) {
            incentivesReady = _processPendingLoss();
        }
        if (incentivesReady && curatorActual > 0) {
            _settleCuratorIncentives(curatorActual, ta, gain);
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

    function _tryDelegateIncentives(bytes memory data) internal returns (bool ok, bytes memory out) {
        (ok, out) = Incentives.layout().facet.delegatecall(data);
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
        _clearPendingLoss();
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
        (uint256 absorbed, bool done) = abi.decode(ret, (uint256, bool));
        if (absorbed != 0) idleLedger += absorbed;
        return done;
    }

    function _settleCuratorIncentives(uint256 actual, uint256 ta, uint256 gain) internal {
        uint256 buffered = abi.decode(
            _delegateIncentives(
                abi.encodeCall(
                    CuratorIncentiveFacet.settleFees, (actual, ta, gain, address(registry), ERC20(asset()).decimals())
                )
            ),
            (uint256)
        );
        if (buffered != 0) idleLedger -= buffered;
    }

    // `pendingProtocolPayment()` retired to VaultLens
    // (docs/LENS-MIGRATION-MAP.md, wave 1): display-only composition of the
    // public `totalAssets`/`lastSettledAssets`/`registry.declaredRate` surface.

    // =================================================================
    // Redemption hook (HP-3, engine-only)
    // =================================================================

    /// @notice In-place swap (position NOT closed): the vault delivers USDC to
    ///         `lender` and keeps the matching CDT (buffer top-up, HP-3). The
    ///         lane always settles in USDC (G9): a USDC-denominated vault serves
    ///         from venue instant liquidity; a non-USDC vault must have
    ///         sourced/swapped USDC (a required ruleset) and serves from its
    ///         held USDC balance — otherwise it under-serves and the engine
    ///         slashes it. Only the CDT matching the USDC actually served is
    ///         pulled (G2: no leak on under-serve). Auth: registry-sourced engine.
    function serveRedemption(uint256 usdcRequested, uint256 cdtIn, address lender)
        external
        override
        onlyRedemptionEngine
        nonReentrant
        returns (uint256 usdcServed)
    {
        // The engine (already verified as the caller) declares the served asset.
        address usdc = IRedemptionServedAsset(msg.sender).servedAsset();

        // G9: deliver USDC.
        if (asset() == usdc) {
            _pullForWithdraw(usdcRequested);
            usdcServed = usdcRequested < idleLedger ? usdcRequested : idleLedger;
            if (usdcServed > 0) idleLedger -= usdcServed;
        } else {
            uint256 bal = IERC20(usdc).balanceOf(address(this));
            usdcServed = usdcRequested < bal ? usdcRequested : bal;
        }

        // G2: pull ONLY the CDT matching what we served (1:1 at peg). Never the
        // full cdtIn — that is the leak an under-serving vault used to keep.
        // Prorate the engine's CDT allocation to actual service. At par
        // (`cdtIn == usdcRequested`) this remains exactly `usdcServed`; when φ
        // is withheld, a partial fill pays the same proportional fee instead
        // of escaping it merely because `usdcServed < cdtIn`.
        if (cdtIn > usdcRequested) cdtIn = usdcRequested;
        uint256 requestedFee = usdcRequested - cdtIn;
        uint256 charged = usdcRequested == 0 ? 0 : requestedFee.mulDiv(usdcServed, usdcRequested);
        uint256 cdtKeep = usdcServed - charged;
        if (cdtKeep > 0) {
            cdt.safeTransferFrom(msg.sender, address(this), cdtKeep);
            cdtBufferLedger += cdtKeep;
        }
        if (usdcServed > 0) IERC20(usdc).safeTransfer(lender, usdcServed);

        // Profit-neutral baseline only when USDC is the accounted asset (a USDC
        // vault): CDT in (buffer) vs asset out. For a non-USDC vault both legs
        // are non-asset tokens, so totalAssets() is untouched. cdtKeep ==
        // usdcServed at peg ⇒ neutral either way.
        if (asset() == usdc) {
            if (cdtKeep >= usdcServed) {
                _baselineAdd(cdtKeep - usdcServed);
            } else {
                _baselineSub(usdcServed - cdtKeep);
            }
        }

        emit RedemptionServed(lender, usdcServed, cdtKeep);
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
        uint256 targetAbs = _grossAssets().mulDiv(bufferTargetWad, WAD);
        if (cdtBufferLedger <= targetAbs) return;
        uint256 excess = cdtBufferLedger - targetAbs;

        if (_isCdtVault()) {
            cdtBufferLedger -= excess;
            idleLedger += excess;
            uint256 deployed =
                _supplyToQueue(excess, ICuratorTrackedAumView(address(registry)).trackedAum(address(this)));
            emit BufferRebalanced(excess, deployed);
            _checkHeldLedgers();
            return;
        }

        // USDC instance: CDT→deposit-asset via the draw tracker.
        cdt.forceApprove(address(drawTracker), excess);
        uint256 usdcOut;
        try drawTracker.drawForVault(excess) returns (uint256 out) {
            usdcOut = out;
        } catch {
            cdt.forceApprove(address(drawTracker), 0);
            return;
        }
        cdtBufferLedger -= excess;
        // The swap's book delta (usdcOut vs excess CDT at 1:1) shifts the
        // baseline so the conversion is not mischarged as gain/loss.
        if (usdcOut >= excess) {
            _baselineAdd(usdcOut - excess);
        } else {
            _baselineSub(excess - usdcOut);
        }
        idleLedger += usdcOut;
        uint256 dep = _supplyToQueue(usdcOut, ICuratorTrackedAumView(address(registry)).trackedAum(address(this)));
        emit BufferRebalanced(excess, dep);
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
        if (msg.sender != guardian && msg.sender != curator && msg.sender != owner) {
            revert NotGuardianOrCurator();
        }
        if (pendingCap[venue].validAt == 0) revert NoPendingCap(venue);
        delete pendingCap[venue];
        emit PendingCapRevoked(venue);
    }

    function _setCap(address venue, uint256 newCap) internal {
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

    function setCurator(address newCurator) external onlyOwner {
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
        _clearPendingLoss();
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

    function setBufferTargetWad(uint256 newTargetWad) external onlyCurator {
        if (newTargetWad > WAD) revert BufferTargetTooHigh();
        bufferTargetWad = newTargetWad;
        emit BufferTargetSet(newTargetWad);
    }

    /// @notice CS-3 ruling C5a — wire the Cdp. Owner-only, SET-ONCE: there is
    ///         no re-wire path, no owner drain path and no post-renounce mover.
    ///         Precedent `Cdp.setDeploymentVaultFactory` (Cdp.sol:1057-1063).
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
    ///         reentrancy. Also the value `Cdp.registerDeploymentVenue` STEP 4
    ///         probes (Cdp.sol:2675-2679) and rejects on zero-or-revert.
    ///
    /// @dev GAS ASYMMETRY — the reason the liquidity walk below is bounded
    ///      rather than a plain loop. The DV answers this view over ONE venue; a
    ///      CuratorVault answers it over up to `MAX_QUEUE_LENGTH` wrappers. The
    ///      `LiquidationEngine._step1_5_venueRecall` probe allots only
    ///      `Cdp.VENUE_VIEW_GAS_LIMIT` (150k) and BANS the venue globally if
    ///      this view reverts or out-of-gases — and a ban RELEASES the coverage
    ///      stamp (Cdp.sol:2901-2905). Weigh the two failure modes:
    ///
    ///        under-statement  ⇒ the LE recalls less than it could this round.
    ///                           Bounded, recoverable, and the LE balance-delta
    ///                           measures what it actually receives anyway, so
    ///                           the number was never trusted.
    ///        out-of-gas       ⇒ global venue ban + released coverage stamp.
    ///                           Unbounded and NOT self-healing.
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
    ///      own balance delta. So the only hard requirements are (i) NONZERO for
    ///      a genuine depositor, because `Cdp.registerDeploymentVenue` STEP 4
    ///      rejects zero-or-revert (Cdp.sol:2675-2679), and (ii) never revert,
    ///      never OOG. `depositPrincipal` satisfies both and keeps STEP 4's
    ///      PER-CALLER meaning intact — it is nonzero exactly for an address that
    ///      deposited and has not fully exited. Direction of error: after gains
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
        uint256 arrears = owedProtocol;
        if (liquid <= arrears) return 0;
        liquid -= arrears;
        return principal < liquid ? principal : liquid;
    }

    /// @inheritdoc ICarryCoverage
    /// @notice CS-1 coverage surface (docs/CARRY-SPINE-DESIGN.md §2, lifted one
    ///         layer by T15): the CDT-value (peg-book 1:1 — the deposit-asset
    ///         amount IS the CDT value on a paired instance) of `user`'s
    ///         DEPLOYED PRINCIPAL. **It is now exactly `depositPrincipal[user]`:
    ///         a pure flow ledger, one SLOAD, no venue reads, no `totalAssets`
    ///         walk, no external call of any kind.**
    ///
    /// @dev OWNER RULING 2026-09-07 (F3), and the measurement that decided it.
    ///
    ///      This used to be `min(_boundedClaim(shares), depositPrincipal[user])`
    ///      — a pooled MARK capped by the cost basis. The mark was deleted, and
    ///      NOT because it was too expensive. `test/CS3CoverageGas.t.sol`
    ///      measured the walk cold, through an external staticcall, over real
    ///      `DeploymentVault4626` venues:
    ///
    ///        queue len   1        3         4         5         10
    ///        cold gas    46,553   111,221   143,555   175,889   337,560
    ///        completes
    ///        under 150k? yes      yes       NO        NO        NO
    ///
    ///      The second row is the finding. The walk is gas-FLOORED, so under
    ///      `Cdp.VENUE_VIEW_GAS_LIMIT` it does not out-of-gas — it `break`s at
    ///      `VENUE_PROBE_GAS_FLOOR` and falls back to a cached venue total. Past
    ///      THREE real venues it therefore stopped pricing venues at all and
    ///      returned a stale figure, while still presenting as an authoritative
    ///      mark. Demonstrated directly: a real 500e18 venue loss taken AFTER
    ///      the cache was stamped read back through a 150k stipend as the FULL
    ///      principal, i.e. the degrade hid precisely the loss the mark existed
    ///      to detect. The owner is not capping queue length (a venue skip-list
    ///      is going in instead), so the mark could not be made honest by
    ///      bounding the fan-out. The choice was never "strong mark vs weak flow
    ///      ledger" — it was an honest ledger versus a mark that silently
    ///      degrades into a cache. Hence this.
    ///
    ///      THE ACCEPTED TRADEOFF, AND AN OPEN GAP. STATED PLAINLY, NOT PAPERED.
    ///
    ///      Coverage is measured from `depositPrincipal` alone. There is no
    ///      mark, so an UNREALIZED LOSS IS INVISIBLE: a venue can halve, and as
    ///      long as nobody exits, `coverageOf` still reports the full deposited
    ///      principal and the borrower keeps zero-rated debt against capital
    ///      that no longer exists. **This error lands on the FREE side** — the
    ///      side the rest of this carry spine refuses on principle
    ///      (Cdp.sol:4082-4084).
    ///
    ///      The intended compensating control is EXCLUSION-ON-REDEMPTION-FAILURE
    ///      (board T6/T10): a vault that cannot serve a redemption loses
    ///      `redemptionExposed` and therefore coverage eligibility, because that
    ///      leg is one of the three in the C2 conjunction. **THAT CONTROL IS NOT
    ///      IMPLEMENTED AS OF 2026-09-07.** Verified by grep, not assumed:
    ///        - `redemptionExposed` has exactly ONE write site, at listing
    ///          (`CuratorRegistry.sol:401`); every other occurrence is a read.
    ///        - `isListed` is set true at `CuratorRegistry.sol:395` and is NEVER
    ///          set false anywhere in `contracts/`.
    ///        - `CuratorRegistry.slash` (`:664-697`) touches NEITHER flag. It
    ///          debits the bond and resets the reputation ramp; that is all.
    ///        - There is no `delist` / `unlist` / `setRedemptionExposed`
    ///          entrypoint anywhere in `contracts/`.
    ///      So a vault can fail every redemption forever, keep both flags, keep
    ///      serving as a canonical coverage venue, and keep zero-rating its
    ///      borrowers' debt. **Until T6/T10 ships, this free-side error is
    ///      UNDETECTED.**
    ///
    ///      What DOES exist, neither of which closes the gap:
    ///        - `DeploymentVaultFactory.unregisterCanonicalCoverageVault`
    ///          (`:248`) kills the `canonicalCoverageVault` leg and therefore
    ///          coverage at the next accrual — but it is `onlyOwner`, requires
    ///          the owner to notice off-chain and act, and freezes permanently
    ///          at renounce.
    ///        - `Cdp.markVenueLiquidationFailed` (`Cdp.sol:2937`) automatically
    ///          releases the coverage stamp — but it fires on a LIQUIDATION
    ///          RECALL failure, not a redemption failure, and only for a
    ///          position actually being liquidated. It is not the T6/T10
    ///          control and does not substitute for it.
    ///
    ///      NOTE for whoever ships T6/T10: this contract previously carried a
    ///      comment asserting the redemption test as a live control. It was
    ///      wrong — the codebase documented a safety property it did not
    ///      implement. Do not reintroduce that sentence without the write site
    ///      to back it. Independently corroborated in
    ///      `docs/STRESS-ACTOR-MATRIX.md:45-56` and its ruling question RQ1
    ///      (`:540-548`, which names this very line), and in
    ///      `docs/REDEMPTION-WAVE-FAILURE-ANALYSIS.md:32-38`. Full write-up:
    ///      `docs/CS3-CONTAINMENT-DESIGN.md` §12.3.
    ///
    ///      WHAT SURVIVES. The loss is still charged the moment it is REALIZED:
    ///      every exit path debits the basis PRO RATA BY SHARES
    ///      (`_debitPrincipalProRata`), so a user who redeems into a halved
    ///      vault retires the full share fraction of their principal and
    ///      coverage falls with it. HP-38b also still holds, and more strongly
    ///      than before: a marked-UP venue cannot mint coverage, because no mark
    ///      is read at all.
    ///
    ///      Returns 0 under read-only reentrancy, unchanged — `Cdp` reads this
    ///      at every accrual and treats any failure or zero as the CHARGE side.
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
        uint256 depositTokenLiquid = idleLedger;
        if (_isCdtVault()) depositTokenLiquid += cdtBufferLedger;
        uint256 len = withdrawQueue.length;
        for (uint256 i = 0; i < len; i++) {
            if (gasleft() < VENUE_PROBE_GAS_FLOOR) break;
            depositTokenLiquid += _venueMaxWithdraw(withdrawQueue[i]);
        }
        if (_isCdtVault()) {
            // asset() == cdt: no conversion path, buffer already folded in.
            return depositTokenLiquid;
        }
        if (gasleft() < TRANSMUTER_TAIL_GAS_FLOOR) return cdtBufferLedger;
        // Paired-asset instance: conversion capped by the Transmuter's LIVE
        // bounds — mirror transmute STEP 2b (LP floor) + STEP 4 (escrow-only,
        // post-P-19), then haircut by the max usage fee (conservative: never
        // over-promise the LE). The `drawTracker` address IS the Transmuter.
        ITransmuterLiquidityView tr = ITransmuterLiquidityView(address(drawTracker));
        uint256 lpDeposited = tr.cumulativePairedDeposited();
        uint256 lpSwapped = tr.cumulativePairedSwappedIn();
        uint256 lpFloorRoom = lpDeposited > lpSwapped ? lpDeposited - lpSwapped : 0;
        uint256 convertible = depositTokenLiquid < lpFloorRoom ? depositTokenLiquid : lpFloorRoom;
        uint256 netCdt =
            convertible - convertible.mulDiv(MembraneConstants.MAX_USAGE_FEE, MembraneConstants.DECIMAL_FRACTIONAL);
        uint256 trCdtBal = cdt.balanceOf(address(drawTracker));
        uint256 escrow = tr.seniorRefillEscrow();
        uint256 trInstant = trCdtBal > escrow ? trCdtBal - escrow : 0;
        if (netCdt > trInstant) netCdt = trInstant;
        return cdtBufferLedger + netCdt;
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
        //          500k `VENUE_CALL_GAS_LIMIT` is still available. `taPre` then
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
        uint256 target = amount < claim ? amount : claim;
        // `target > 0` already implies `taPre > 0` (a zero-asset vault floors
        // every claim to 0 under the virtual-share offset); the explicit guard
        // is here because a division-by-zero revert on this path is not a
        // failed recall, it is a global venue ban plus a deleted coverage stamp.
        if (target == 0 || taPre == 0) return 0;

        // [STEP 1: serve from the pre-converted CDT buffer.]
        uint256 fromBuffer = target < cdtBufferLedger ? target : cdtBufferLedger;
        uint256 valueSpent = fromBuffer; // deposit-token-equivalent burned from the pool

        // [STEP 2: gather deposit token (idle first, then the withdrawQueue)
        //          and convert if this is a paired-asset instance.]
        uint256 stillNeeded = target - fromBuffer;
        uint256 cdtFromConversion = 0;
        if (stillNeeded > 0 && (_isCdtVault() || address(drawTracker).code.length != 0)) {
            if (idleLedger < stillNeeded && gasleft() > REPAY_RESERVE_GAS) {
                // Queue walk with reserve gas. `_pullForWithdraw` already
                // try/catches each venue so no venue revert bubbles, but the
                // gas cap is still load-bearing: an OOG inside a child call
                // burns 63/64 of the remaining gas, and without the external
                // shim there would be nothing left to burn shares and deliver.
                try this.extRecallPull{gas: gasleft() - REPAY_RESERVE_GAS}(stillNeeded) {} catch {}
            }
            uint256 gathered = stillNeeded < idleLedger ? stillNeeded : idleLedger;
            if (_isCdtVault()) {
                // asset() == cdt: the gathered deposit token IS CDT, no
                // conversion path and no usage fee.
                idleLedger -= gathered;
                cdtFromConversion = gathered;
                valueSpent += gathered;
            } else if (gathered > 0) {
                // Transmuter conversion (permissionless paired→CDT direction),
                // the SAME path `settleProtocolPayment` uses. The
                // `retrievableCdt` read in this same tx already reflected the
                // live bound, but clamp defensively via try/catch.
                idleLedger -= gathered;
                uint256 preCdt = cdt.balanceOf(address(this));
                IERC20 a = IERC20(asset());
                a.forceApprove(address(drawTracker), gathered);
                try ITransmuteSwap(address(drawTracker)).transmute(false, gathered, address(this)) {
                    cdtFromConversion = cdt.balanceOf(address(this)) - preCdt;
                    valueSpent += gathered;
                    a.forceApprove(address(drawTracker), 0);
                } catch {
                    // Conversion refused: zero the approval, restore the
                    // ledger, serve buffer only.
                    a.forceApprove(address(drawTracker), 0);
                    idleLedger += gathered;
                }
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
        uint256 burn = valueSpent.mulDiv(supply, taPre, Math.Rounding.Ceil);
        if (burn > sharesBefore) burn = sharesBefore;
        ICuratorAllocatorBurn(registry.curatorAllocator()).onSharesBurned(user, burn, valueSpent);
        _burn(user, burn);

        // [STEP 3b — R3.]
        // CS-1: an LE recall DOES consume the user's principal, and it consumes
        // it PRO RATA BY THE SHARES JUST BURNED — the same rule every other exit
        // path uses (see `_debitPrincipalProRata`). R3 survives the change and
        // is now structural rather than a choice of subtrahend: the burn basis
        // is the PRE-FEE `valueSpent`, so a paired-asset instance's Transmuter
        // usage fee is charged to the liquidated user through the share count,
        // and the principal debit follows that share count exactly. Debiting the
        // post-fee `sent` would have left principal inflated by the fee — free
        // coverage — and debiting `valueSpent` directly would have been the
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
        _baselineSub(valueSpent);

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
        if (msg.sender != address(this)) revert OnlySelf();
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
        uint256 len = supplyQueue.length;
        for (uint256 i = 0; i < len && remaining > 0; i++) {
            address venue = supplyQueue[i];
            uint256 cap = venueCap[venue];
            if (cap == 0) continue;
            uint256 current = _venueAssets(venue);
            if (current >= cap) continue;
            uint256 headroom = cap - current;
            uint256 amt = remaining < headroom ? remaining : headroom;
            uint256 supplied = _supplyToVenue(venue, amt, managedBasis);
            idleLedger -= supplied;
            deployed += supplied;
            remaining -= supplied;
        }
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
        if (venue.code.length == 0) return 0;
        try IERC4626(venue).balanceOf(address(this)) returns (uint256 bal) {
            if (bal == 0) return 0;
            try IERC4626(venue).convertToAssets(bal) returns (uint256 v) {
                return v;
            } catch {
                return 0;
            }
        } catch {
            return 0;
        }
    }

    function _requireNoVenuePositions() private {
        address[] memory venues = withdrawQueue;
        _delegateIncentives(abi.encodeCall(CuratorIncentiveFacet.requireNoVenuePositions, (venues)));
    }

    function _venueMaxWithdraw(address venue) internal view returns (uint256) {
        if (venue.code.length == 0) return 0; // see _venueAssets (non-contract guard)
        try IERC4626(venue).maxWithdraw(address(this)) returns (uint256 v) {
            return v;
        } catch {
            return 0;
        }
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
        uint256 managedBasis = ICuratorTrackedAumView(address(registry)).trackedAum(address(this));
        // The delegate subcall makes our measured pre/withdraw/post sequence atomic.
        // If either balance view fails after a successful venue withdrawal, the
        // child frame rolls the withdrawal back and this best-effort path skips
        // the venue; slashing never trusts a venue-returned shares value.
        (bool ok, bytes memory ret) = max == 0
            ? _tryDelegateIncentives(
                abi.encodeCall(CuratorIncentiveFacet.measuredRedeemWorthless, (venue, asset(), managedBasis))
            )
            : _tryDelegateIncentives(
                abi.encodeCall(CuratorIncentiveFacet.measuredWithdraw, (venue, amt, asset(), managedBasis))
            );
        if (!ok) return 0;
        got = abi.decode(ret, (uint256));
    }

    /// @dev idle + Σ venue instant maxWithdraw (+ CDT buffer on a CDT vault).
    function _instantLiquidity() internal view returns (uint256) {
        uint256 liq = idleLedger;
        if (_isCdtVault()) liq += cdtBufferLedger;
        uint256 len = withdrawQueue.length;
        for (uint256 i = 0; i < len; i++) {
            liq += _venueMaxWithdraw(withdrawQueue[i]);
        }
        return liq;
    }

    function _zeroFloorSub(uint256 a, uint256 b) internal pure returns (uint256) {
        return a > b ? a - b : 0;
    }

    function _baselineAdd(uint256 amount) internal {
        lastSettledAssets += amount;
    }

    function _baselineSub(uint256 amount) internal {
        lastSettledAssets = _zeroFloorSub(lastSettledAssets, amount);
    }
}
