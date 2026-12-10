// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {MembraneAccessControl} from "./lib/AccessControl.sol";
import {MembraneConstants} from "./lib/Constants.sol";
import {MembraneMath} from "./lib/Math.sol";
import {IMintableBurnableERC20} from "./lib/Tokenfactory.sol";
import {RevenueDistributorInvariants} from "./invariants/RevenueDistributorInvariants.sol";

// =====================================================================
// Cross-organ interfaces (Phase D dependents)
//
// These are re-exported locally so RevenueDistributor's existing
// downstream consumers (mocks, tests, regression suites) keep their
// import path stable. The canonical signatures live in
// `contracts/interfaces/IPhaseD.sol`; this file defines compatible
// type-aliases of the same selectors.
// =====================================================================

// REMEDIATION (RevDist lender-pool cleanup): `ILenderCountSource` deleted.
// Lenders are not a separate revenue destination in this port; the
// disco-portion ALWAYS routes unconditionally to Disco. The legacy
// "route to a lender pool when one exists" branch was dead code — it had
// no on-chain claim path and was tagged "SPEC DIVERGENCE (RDP-8)". The
// `distribute()` flow is now a straight 4-way split: junior / senior /
// disco / reserve.

/// @title  ITransmuterRefill
/// @notice The senior-haircut refill priority entry into the Transmuter.
/// @dev    Per `BAD_DEBT_WATERFALL.md §5.2`: RevenueDistributor calls
///         `refillSeniorClaim(asset, seniorPortion)` BEFORE crediting the
///         senior tranche normally. The Transmuter consumes the lesser of
///         `seniorPortion` and the asset's outstanding claim and returns the
///         consumed amount. The remainder distributes normally.
///         Phase D contract — interface stubbed here so the address can be
///         wired up after Transmuter ships. Default `address(0)` falls back
///         to "no refill" (TODO log).
interface ITransmuterRefill {
    function refillSeniorClaim(bytes32 asset, uint256 seniorPortion) external returns (uint256 consumed);

    /// @notice GLOBAL largest-first recap: apply up to `amount` CDT to the
    ///         biggest open haircut claim across ALL assets, then the next,
    ///         until exhausted or no hole remains. Returns CDT consumed.
    function refillLargestFirst(uint256 amount) external returns (uint256 consumed);

    /// @notice Sum of all open haircut claims across all assets (auto-getter).
    ///         O(1) "is any hole open?" gate for `distribute()`.
    function totalOutstandingHole() external view returns (uint256);
}

/// @title  IDiscoExcessYield
/// @notice The empty-lender excess-yield routing target.
/// @dev    Per `AUTONOMOUS_COLLATERAL.md §5` (enhancement #6): when an
///         asset's lender count is zero, the lender-share of revenue routes
///         to LTV Disco instead of being divided among (non-existent) lenders.
///         Phase D contract — interface stubbed here so the address can be
///         wired up after LtvDisco ships. Default `address(0)` falls back to
///         leaving the share in the epoch accumulator (TODO log).
interface IDiscoExcessYield {
    function addExcessYield(bytes32 asset, uint256 amount) external;
}

/// @title  ITransmuterAddRevenue
/// @notice Mirrors `IPhaseD.ITransmuterAddRevenue`. The Transmuter's single
///         per-tranche revenue entrypoint (`Transmuter.addRevenue`, the
///         Rust-parity port of `Transmuter::AddRevenue`). RevenueDistributor
///         grants a scoped allowance and the Transmuter pulls via
///         `Tokenfactory.pull` → `safeTransferFrom` (RDP-6 / RDP-7).
/// @dev    PORT HISTORY: this replaces a `creditJuniorRevenue` /
///         `creditSeniorRevenue` pair that was declared here and in
///         `IPhaseD` but never implemented by any Transmuter. Every tranche
///         credit therefore reverted on an unknown selector, was swallowed
///         by the try/catch in `_creditTrancheRevenue`, and the CDT was
///         parked in `heldTransmuter{Junior,Senior}For` where `flushHeld`
///         retried the same missing selector forever. Tests missed it
///         because each supplied its own mock implementing the dead
///         interface — there was no test against a real Transmuter.
interface ITransmuterAddRevenue {
    function addRevenue(bytes32 asset, bool junior, uint256 amount) external;
}

/// @notice Fee-free custody handoff for the Transmuter's configured paired asset.
/// @dev Amounts are native token units. The token address is read from the
///      Transmuter so an authorized source cannot substitute another asset.
interface ITransmuterPairedRevenue {
    function pairedAsset() external view returns (address);
    function acceptPairedRevenue(uint256 amount) external;
}

/// @title  RevenueDistributor
/// @notice Solidity port of `specs/quint/organs/revenue_distributor.qnt` with
///         three port-specific enhancements:
///           1. Reserve auto-drain (BAD_DEBT_WATERFALL.md §1) — `absorbFromReserve`
///              callable only by the CDP. Replaces the Rust `WithdrawReserve`
///              operator action; reserve has exactly one exit path.
///           2. Senior-haircut refill priority (BAD_DEBT_WATERFALL.md §5) —
///              `distribute()` calls `transmuter.refillSeniorClaim` BEFORE
///              crediting the senior tranche normally; the consumed amount
///              flows to the haircut claim, the remainder distributes
///              normally.
///           3. Empty-lender excess-yield routing (AUTONOMOUS_COLLATERAL.md §5,
///              enhancement #6) — when `lendersFor[asset] == 0`, the
///              lender-share routes to LTV Disco via `addExcessYield`.
/// @dev    Per the rate-assurance-only runtime-invariant model, this contract
///         does NOT call `_checkInvariants()` defensively. The invariant
///         library predicates are exercised exclusively from the Foundry
///         handler at `test/invariants/RevenueDistributorInvariants.t.sol`.
///         Constructor + `_applyConfigChange` validate the split-sums-to-one
///         invariant at config-write; runtime arithmetic preserves it.
///
///         AUDIT-REMEDIATIONS (2026-05-10):
///         - R-1 / RDP-1: `recordRevenue` is gated on an authorized-caller
///           allowlist plus the CDP shortcut. Anyone else reverts NotAuthorized.
///         - R-2 / RDP-10: `distribute()` is `nonReentrant` and zeroes the
///           epoch accumulator BEFORE any external call (CEI fix).
///         - R-5: `absorbFromReserve` clamps `absorbed` to the actual CDT
///           balance so a virtually-inflated `reserveAccumulation` cannot DoS.
///         - R-8 / RDP-9: `distribute()` enforces the dispersal window when
///           `revenueDispersalWindowS > 0`.
///         - R-7: `ReentrancyGuard` is inherited; `distribute()`,
///           `absorbFromReserve()`, `recordRevenue()` are guarded.
///         - RDP-6 / RDP-7: junior and senior remainders are now routed via
///           `addRevenue(asset, junior, amount)` when the Transmuter
///           target is wired; otherwise TODO log + CDT remains in escrow.
contract RevenueDistributor is MembraneAccessControl, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // -----------------------------------------------------------------
    // Types — quint/organs/revenue_distributor.qnt:34-66
    // -----------------------------------------------------------------

    /// @notice Mirrors `RevenueSplit` from
    ///         `quint/organs/revenue_distributor.qnt:40-45`. The four ratios
    ///         MUST sum to `MembraneConstants.DECIMAL_FRACTIONAL` (1e18).
    struct RevenueSplit {
        uint256 disco_ratio;
        uint256 junior_ratio;
        uint256 senior_ratio;
        uint256 reserve_ratio;
    }

    bytes4 private constant CURATOR_REGISTRY_SELECTOR = bytes4(keccak256("curatorRegistry()"));
    bytes4 private constant VAULT_FACTORY_SELECTOR = bytes4(keccak256("vaultFactory()"));
    bytes4 private constant IS_LISTED_SELECTOR = bytes4(keccak256("isListed(address)"));
    bytes4 private constant IS_FACTORY_VAULT_SELECTOR = bytes4(keccak256("isFactoryVault(address)"));
    bytes4 private constant VAULT_REGISTRY_SELECTOR = bytes4(keccak256("registry()"));
    bytes4 private constant DRAW_TRACKER_SELECTOR = bytes4(keccak256("drawTracker()"));
    bytes4 private constant REVENUE_DISTRIBUTOR_SELECTOR = bytes4(keccak256("revenueDistributor()"));
    bytes4 private constant ASSET_SELECTOR = bytes4(keccak256("asset()"));

    // -----------------------------------------------------------------
    // Immutable wiring
    // -----------------------------------------------------------------

    /// @notice The canonical asset (CDT). Reserve and revenue accumulate in
    ///         this token; the auto-drain calls `cdt.burn(this, amount)`.
    IERC20 public immutable cdt;

    /// @notice PORT-ONLY founder revenue skim (no Rust analogue). Recipient
    ///         of the 1% off-the-top carve in `distribute()` (STEP D-2.5) —
    ///         a CONTRACT (FounderRevenue.sol), never an EOA, so the founder
    ///         can layer programmability later. Zero ⇒ skim disabled.
    /// @dev    The Rust "promises" mechanism (the only off-the-top carve in
    ///         the source of truth) was not ported; the founder skim
    ///         occupies that vacant slot. Immutable: governance cannot
    ///         redirect the founder's revenue share.
    address public immutable founderRevenueRecipient;

    /// @notice Timestamp at which the founder skim auto-expires:
    ///         `Vesting.founderVestStart + FOUNDER_VEST_DURATION_S`.
    ///         The skim is active while `block.timestamp < expiry` (STRICT
    ///         `<` — off the same second the founder vest curve completes).
    uint64 public immutable founderRevenueExpiry;

    /// @notice PORT-ONLY: true while the founder has its own skim turned off
    ///         (`setFounderSkimOff`). A TOGGLE: the founder can turn the
    ///         skim back on, never past `founderRevenueExpiry`. While true
    ///         the full revenue goes through the 4-way split. Owner
    ///         instructions 2026-12-07 and 2026-12-09 (board Q189, Q191).
    bool public founderSkimOff;

    // -----------------------------------------------------------------
    // Storage
    // -----------------------------------------------------------------

    /// @notice The four-way revenue split. Sum is invariant 1e18.
    RevenueSplit public revenueSplit;

    /// @notice Reserve CDT held by the contract. Sole exit: `absorbFromReserve`.
    /// @dev    Per BAD_DEBT_WATERFALL.md §1, the Rust `WithdrawReserve` operator
    ///         action is removed; reserve has exactly one exit path.
    uint256 public reserveAccumulation;

    /// @notice Total CDT consumed by per-asset senior haircut refills.
    /// @dev    SEMANTIC NOTE (R-3 partial mitigation): this counter is a
    ///         CUMULATIVE-CONSUMED running total — once the Transmuter pulls
    ///         the consumed CDT out of this contract via `safeTransferFrom`,
    ///         the funds are physically held inside the Transmuter, NOT this
    ///         contract. Integrators MUST NOT treat this value as "CDT held
    ///         in escrow". For the on-chain held-escrow figure, query
    ///         `Transmuter.seniorRefillEscrow`. R-3 also recommends removing
    ///         these fields entirely; we keep them as an analytics-only
    ///         counter to avoid a breaking ABI change.
    uint256 public seniorHaircutHeld;

    /// @notice Per-asset cumulative senior haircut consumed — analytics only
    ///         (see `seniorHaircutHeld` note).
    mapping(bytes32 => uint256) public seniorHaircutHeldFor;

    /// @notice Last distribution timestamp (window throttle).
    uint64 public lastDistributionTime;

    /// @notice Batched-distribution window (seconds).
    /// @dev    REMEDIATION (Phase O Stream 3.D — `setRevenueDispersalWindow`
    ///         deletion + constant promotion): the window is now the
    ///         protocol-level constant `MembraneConstants.REVENUE_DISPERSAL_WINDOW_S`
    ///         (1 day). Previously this was a settable storage slot and
    ///         then briefly an immutable constructor parameter; both
    ///         shapes are gone. The cadence is now baked in protocol
    ///         constants — tune by redeploying + Stream-3.B migration if
    ///         absolutely necessary. A `revenueDispersalWindowS()` view
    ///         is preserved below for ABI back-compat (returns the
    ///         constant unchanged).

    /// @notice Per-asset epoch accumulation. While `badDebtActive` is true,
    ///         all incoming revenue routes here for later sweep.
    mapping(bytes32 => uint256) public epochRevenueAccumulation;

    /// @notice Per-asset cumulative attribution (for routing analytics).
    mapping(bytes32 => uint256) public perAssetRevenueAttribution;

    // -----------------------------------------------------------------
    // Held-revenue ledgers (sink not yet wired, or a credit reverted)
    // -----------------------------------------------------------------
    // When a sink (`transmuter` / `discoExcessYield`) is `address(0)` at
    // distribute() time — or wired but its credit call reverts — the
    // corresponding CDT portion is NOT stranded as opaque balance. It is
    // recorded here against the asset, the CDT stays in this contract, and
    // `flushHeld(asset)` (or the auto-flush on `setTransmuter` /
    // `setDiscoExcessYield`) pushes it to the sink once available.
    // Conservation: the CDT for every nonzero held entry is physically
    // present in this contract until flushed.

    /// @notice Junior-tranche CDT held for `asset` awaiting the Transmuter.
    mapping(bytes32 => uint256) public heldTransmuterJuniorFor;
    /// @notice Senior-tranche CDT (haircut-refill + remainder) held for
    ///         `asset` awaiting the Transmuter. On flush the haircut-refill
    ///         claim is FIFO-prioritized (BAD_DEBT_WATERFALL.md §5.2) before
    ///         the remainder reaches new-epoch senior stakers.
    mapping(bytes32 => uint256) public heldTransmuterSeniorFor;
    /// @notice Disco-portion CDT held for `asset` awaiting the Disco sink.
    mapping(bytes32 => uint256) public heldDiscoFor;

    /// @notice Enumerable set of assets that have EVER accrued held revenue,
    ///         so the on-wire flush can iterate. Append-only + deduped; never
    ///         pruned (bounded by the collateral-asset count). Entries whose
    ///         held ledgers are all zero are skipped by the flush.
    bytes32[] private _heldAssets;
    mapping(bytes32 => bool) private _heldAssetKnown;

    // REMEDIATION (RevDist lender-pool cleanup): the `lendingPool` storage
    // and `lendersFor(asset)` view are deleted. The disco-portion of every
    // distribute call now routes unconditionally to Disco; there is no
    // separate lender destination in this port.

    /// @notice Bad-debt-active gate. When true, `distribute()` accumulates to
    ///         `epochRevenueAccumulation` instead of distributing.
    bool public badDebtActive;

    // -----------------------------------------------------------------
    // Cross-organ wiring (settable; default address(0))
    // -----------------------------------------------------------------

    /// @notice The CDP address. Sole authorized caller of `absorbFromReserve`.
    /// @dev    Default `address(0)` — must be set before the CDP-driven cascade
    ///         can call into reserve. Per `BAD_DEBT_WATERFALL.md §1`.
    address public cdpContract;

    /// @notice The Transmuter address. When set, `distribute()` calls
    ///         `refillSeniorClaim` BEFORE crediting the senior tranche, and
    ///         routes junior + senior remainders via the credit hooks.
    ///         Default `address(0)` — Phase D wiring; until then portions
    ///         remain in this contract with a TODO log per call.
    /// @dev    Per `BAD_DEBT_WATERFALL.md §5`.
    ITransmuterRefill public transmuter;

    /// @notice The LTV Disco address. Receives the lender-share when
    ///         `lendersFor[asset] == 0`.
    ///         Default `address(0)` — Phase D wiring; until then the share
    ///         accumulates in `epochRevenueAccumulation` with a TODO log.
    /// @dev    Per `AUTONOMOUS_COLLATERAL.md §5`.
    IDiscoExcessYield public discoExcessYield;

    /// @notice Per-address allowlist of accounts permitted to call
    ///         `recordRevenue`. Designed to mirror the Rust auth surface for
    ///         "revenue-producing organs" (Debt, Auction, Acquisition, etc.).
    ///         Always implicitly includes `cdpContract`.
    /// @dev    Owner-only `setRevenueSource(addr, allowed)` toggles each.
    ///         R-1 / RDP-1 remediation: closes the unauthenticated entrypoint.
    mapping(address => bool) public revenueSources;

    /// @notice Sources allowed to bypass the CDT split and route paired-asset
    ///         revenue in full to the Transmuter's unallocated paired pot.
    mapping(address => bool) public transmuterOnlyRevenueSources;

    // -----------------------------------------------------------------
    // Errors
    // -----------------------------------------------------------------

    error NotCdp();
    error ZeroAmount();
    error SplitDoesNotSumToOne(uint256 sum);
    error UnknownConfigField(bytes32 fieldId);

    /// @notice A founder recipient was supplied with an expiry that is not
    ///         in the future. Raised by the constructor.
    error FounderExpiryInPast(uint64 expiry);

    /// @notice Caller is neither the CDP nor on the `revenueSources` allowlist.
    ///         Raised by `recordRevenue` (R-1).
    error NotAuthorized(address caller);

    /// @notice The dispersal window has not elapsed since the last call.
    ///         Raised by `distribute` (R-8).
    error WindowNotElapsed(uint64 nextEligibleAt);

    /// @notice A sink (`transmuter` / `discoExcessYield`) is already wired.
    ///         Sinks are SET-ONCE: re-pointing a wired sink is forbidden so a
    ///         compromised owner cannot redirect held revenue to a hostile
    ///         contract. To migrate, redeploy. Raised by the sink setters.
    error SinkAlreadyWired();
    error PairedAssetUnavailable();
    error PairedTransferMismatch(uint256 expected, uint256 received);
    error PairedRevenueNotConserved(uint256 balanceBefore, uint256 balanceAfter);

    // =================================================================
    // Runtime invariant violation errors (PHASE-N1).
    // =================================================================

    error InvariantViolation_inv_split_sums_to_one();
    error InvariantViolation_inv_owner_governance_distinct();
    error InvariantViolation_inv_no_unilateral_capital_loss_path_RD();
    error InvariantViolation_inv_failed_distributions_nonneg();
    error InvariantViolation_inv_reserve_nonneg();

    // -----------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------

    event RevenueDeposited(bytes32 indexed asset, uint256 amount, address indexed source);
    event Distributed(
        bytes32 indexed asset,
        uint256 totalAmount,
        uint256 reservePortion,
        uint256 discoPortion,
        uint256 juniorPortion,
        uint256 seniorPortion,
        uint256 seniorRefillConsumed,
        uint256 recapConsumed
    );
    /// @notice GLOBAL largest-first hole recap consumed part of this asset's
    ///         revenue before any normal split (BAD_DEBT_WATERFALL.md recap).
    ///         `holeRemaining` is the protocol-wide `totalOutstandingHole` after.
    event HoleRecapitalized(bytes32 indexed asset, uint256 consumed, uint256 holeRemaining);
    event ReserveAccumulated(uint256 amount, uint256 newTotal);
    event ReserveAbsorbed(uint256 amount, uint256 newTotal);
    /// @notice A tranche's pending epoch revenue was drained+burned against bad
    ///         debt by the cascade (BAD_DEBT_WATERFALL.md revenue stops).
    event PendingRevenueAbsorbed(bytes32 indexed asset, uint256 amount, uint256 newPending);
    event EpochAccumulated(bytes32 indexed asset, uint256 amount);
    event BadDebtToggled(bool active);
    event SplitUpdated(uint256 disco, uint256 junior, uint256 senior, uint256 reserve);
    // REMEDIATION (RevDist lender-pool cleanup): `LendingPoolUpdated` removed.
    event CdpContractUpdated(address previous, address current);
    event TransmuterUpdated(address previous, address current);
    event DiscoExcessYieldUpdated(address previous, address current);
    // Phase O Stream 3.D: `RevenueDispersalWindowUpdated` removed along with
    // `setRevenueDispersalWindow` — the window is now immutable.
    event RevenueSourceSet(address indexed source, bool allowed);
    event TransmuterOnlyRevenueSourceSet(address indexed source, bool allowed);
    event PairedRevenueRouted(address indexed source, address indexed pairedAsset, uint256 amount);
    event TodoTransmuterUnset(bytes32 indexed asset, uint256 seniorPortion);
    event TodoDiscoUnset(bytes32 indexed asset, uint256 lenderShare);
    event TodoJuniorCreditUnset(bytes32 indexed asset, uint256 juniorPortion);
    event TodoSeniorCreditUnset(bytes32 indexed asset, uint256 seniorRemainder);
    event JuniorCredited(bytes32 indexed asset, uint256 amount);
    event SeniorCredited(bytes32 indexed asset, uint256 amount);
    /// @notice Disco-portion successfully credited to the Disco sink. The
    ///         Disco contract PULLS via `transferFrom`, so the credit path
    ///         approves-then-calls (NOT transfer-then-call); see `_creditDisco`.
    event DiscoCredited(bytes32 indexed asset, uint256 amount);
    /// @notice Disco credit call reverted; allowance cleared, CDT stays held.
    event DiscoCreditFailed(bytes32 indexed asset, uint256 amount);
    /// @notice Held revenue for `asset` flushed to its now-wired sink.
    event HeldRevenueFlushed(bytes32 indexed asset, uint256 amount);
    /// @notice REMEDIATION (M1-RD-1): emitted when a per-tranche credit call
    ///         to the Transmuter reverts. The corresponding `forceApprove`
    ///         allowance is cleared, the CDT stays in this contract, and
    ///         the rest of the distribution proceeds.
    event TrancheCreditFailed(bytes32 indexed asset, bool junior, uint256 amount);
    /// @notice REMEDIATION (M1-RD-1): emitted when the senior-haircut refill
    ///         call to the Transmuter reverts. Allowance is cleared so a
    ///         subsequent reentrant call cannot spend the residual.
    event SeniorRefillFailed(bytes32 indexed asset, uint256 amount);
    /// @notice PORT-ONLY: 1% founder skim carved off the top of a
    ///         distribution and pushed to `founderRevenueRecipient`.
    ///         `Distributed.totalAmount` stays GROSS (pre-skim) — this event
    ///         is the additive skim record.
    event FounderRevenueSkimmed(bytes32 indexed asset, uint256 amount);
    /// @notice PORT-ONLY: the founder turned its skim off (`off` true) or
    ///         back on (`off` false).
    event FounderSkimOffSet(bool off);

    // -----------------------------------------------------------------
    // Modifiers
    // -----------------------------------------------------------------

    modifier onlyCdp() {
        if (msg.sender != cdpContract) revert NotCdp();
        _;
    }

    // -----------------------------------------------------------------
    // Constructor
    // -----------------------------------------------------------------

    /// @notice Deploy a RevenueDistributor with the four-way split.
    /// @param owner_       Owner of the contract (admin role).
    /// @param governance_  Governance multisig (config tuning).
    /// @param cdt_         The CDT ERC20.
    /// @param initialSplit Four-way split. MUST sum to 1e18.
    /// @param founderRecipient_ PORT-ONLY founder skim recipient (the
    ///                     FounderRevenue contract; deploys before this).
    ///                     Zero disables the skim.
    /// @param founderExpiry_ Skim auto-expiry; must equal
    ///                     `Vesting.founderVestStart + FOUNDER_VEST_DURATION_S`
    ///                     (asserted by the deploy script's conformance gate).
    /// @dev [STEP CTOR-1]: install access roles + null-check the CDT pointer.
    /// @dev [STEP CTOR-2]: validate the initial split (sum-to-one, per-cap)
    ///                     + founder expiry-in-future when recipient set.
    /// @dev [STEP CTOR-3]: persist immutables + first distribution
    ///                     timestamp (so the window throttle starts NOW).
    ///
    /// REMEDIATION (Phase O Stream 3.D): the legacy `windowS` constructor
    /// arg is gone. The window is now `MembraneConstants.REVENUE_DISPERSAL_WINDOW_S`.
    constructor(
        address owner_,
        address governance_,
        IERC20 cdt_,
        RevenueSplit memory initialSplit,
        address founderRecipient_,
        uint64 founderExpiry_
    ) {
        // [STEP CTOR-1]
        _initAccessControl(owner_, governance_);
        if (address(cdt_) == address(0)) revert ZeroAddress();
        // [STEP CTOR-2]
        _validateSplit(initialSplit);
        if (founderRecipient_ != address(0) && founderExpiry_ <= block.timestamp) {
            revert FounderExpiryInPast(founderExpiry_);
        }
        // [STEP CTOR-3]
        cdt = cdt_;
        revenueSplit = initialSplit;
        lastDistributionTime = uint64(block.timestamp);
        founderRevenueRecipient = founderRecipient_;
        founderRevenueExpiry = founderExpiry_;
        // [/STEP CTOR-3]
    }

    // -----------------------------------------------------------------
    // Revenue intake
    // -----------------------------------------------------------------

    /// @notice Record CDT revenue for `asset`. The CDP's repay path (or
    ///         another allow-listed organ) transfers real CDT to this
    ///         address; this function is the bookkeeping entrypoint used to
    ///         attribute the deposit to a collateral denom.
    /// @dev    The CDT is assumed to already be in this contract (mint-to or
    ///         pull-pattern depending on the caller); we only update the
    ///         per-asset attribution and the epoch accumulator. The actual
    ///         distribution happens in `distribute()`.
    ///
    ///         PORT NOTE: the Rust contract's `set_promises` route required
    ///         the caller to attach CDT funds (Cosmos `info.funds` model).
    ///         The EVM port can NOT enforce that on-call CDT was delivered
    ///         because there is no native attachment; instead we rely on the
    ///         calling contract (Debt/Auction/Acquisition) to have minted
    ///         the CDT to this address BEFORE recording. The auth gate below
    ///         keeps this trust scoped to known organs.
    ///
    ///         AUDIT R-1: previously permissionless. Now gated on CDP +
    ///         `revenueSources` allowlist. Owner toggles allowlist members
    ///         off-line via `setRevenueSource`.
    ///
    /// @param  asset  per-collateral key for the revenue attribution.
    /// @param  amount CDT amount being recorded — already in this contract.
    /// @custom:cite contracts/revenue-distributor/src/contract.rs:173-250
    function recordRevenue(bytes32 asset, uint256 amount) external nonReentrant {
        // [STEP RR-1: auth gate (R-1 / RDP-1)]
        // The CDP is always allowed (it is the canonical revenue producer);
        // any other source must be explicitly enabled by the owner via
        // `setRevenueSource`. Anyone else reverts NotAuthorized.
        if (msg.sender != cdpContract && !revenueSources[msg.sender]) {
            revert NotAuthorized(msg.sender);
        }
        // [/STEP RR-1]

        // [STEP RR-2: zero-amount guard]
        if (amount == 0) revert ZeroAmount();
        // [/STEP RR-2]

        // [STEP RR-3: accumulators]
        // Two write-only counters: `perAssetRevenueAttribution` is the
        // cumulative total over time for off-chain analytics; the
        // per-asset epoch accumulator is what `distribute()` reads + zeros.
        perAssetRevenueAttribution[asset] += amount;
        epochRevenueAccumulation[asset] += amount;
        // [/STEP RR-3]

        emit RevenueDeposited(asset, amount, msg.sender);
        _checkInvariants();
    }

    /// @notice Pull native paired-token units from an explicitly authorized
    ///         source and route the full amount to the Transmuter.
    /// @dev This path deliberately bypasses CDT epoch attribution and the
    ///      founder/Disco/tranche/reserve split. The Transmuter records the
    ///      amount in its dedicated `unallocatedPairedRevenue` reserve; no swap or usage fee
    ///      is charged. Explicitly authorized system sources remain valid. A
    ///      CuratorVault is authorized without a per-vault allowlist only when
    ///      it is listed by the Registry derived from the wired Transmuter,
    ///      recognized by that Registry's primary factory, and exposes the
    ///      exact immutable Registry/Transmuter/distributor/paired-asset wires.
    ///      Exact balance-delta checks reject fee-on-transfer assets.
    function recordPairedRevenue(uint256 amount) external nonReentrant {
        address tm = address(transmuter);
        if (!transmuterOnlyRevenueSources[msg.sender] && !_isCanonicalCuratorVault(msg.sender, tm)) {
            revert NotAuthorized(msg.sender);
        }
        if (amount == 0) revert ZeroAmount();

        if (tm == address(0)) revert PairedAssetUnavailable();
        IERC20 paired = IERC20(ITransmuterPairedRevenue(tm).pairedAsset());
        if (address(paired) == address(0)) revert PairedAssetUnavailable();

        uint256 balanceBefore = paired.balanceOf(address(this));
        paired.safeTransferFrom(msg.sender, address(this), amount);
        uint256 received = paired.balanceOf(address(this)) - balanceBefore;
        if (received != amount) revert PairedTransferMismatch(amount, received);

        paired.forceApprove(tm, amount);
        ITransmuterPairedRevenue(tm).acceptPairedRevenue(amount);
        if (paired.allowance(address(this), tm) != 0) paired.forceApprove(tm, 0);

        uint256 balanceAfter = paired.balanceOf(address(this));
        if (balanceAfter != balanceBefore) revert PairedRevenueNotConserved(balanceBefore, balanceAfter);
        emit PairedRevenueRouted(msg.sender, address(paired), amount);
    }

    /// @dev PORT-ONLY automatic provenance branch for primary-factory
    ///      CuratorVaults. Every read is fail-closed and exact-width so a
    ///      malformed caller cannot become authorized through ABI ambiguity.
    function _isCanonicalCuratorVault(address source, address tm) private view returns (bool) {
        if (source.code.length == 0 || tm.code.length == 0) return false;

        (bool ok, address registry) = _readAddress(tm, abi.encodeWithSelector(CURATOR_REGISTRY_SELECTOR));
        if (!ok || registry.code.length == 0) return false;

        address factory;
        (ok, factory) = _readAddress(registry, abi.encodeWithSelector(VAULT_FACTORY_SELECTOR));
        if (!ok || factory.code.length == 0) return false;
        if (!_readTrue(registry, abi.encodeWithSelector(IS_LISTED_SELECTOR, source))) return false;
        if (!_readTrue(factory, abi.encodeWithSelector(IS_FACTORY_VAULT_SELECTOR, source))) return false;

        address wired;
        (ok, wired) = _readAddress(source, abi.encodeWithSelector(VAULT_REGISTRY_SELECTOR));
        if (!ok || wired != registry) return false;
        (ok, wired) = _readAddress(source, abi.encodeWithSelector(DRAW_TRACKER_SELECTOR));
        if (!ok || wired != tm) return false;
        (ok, wired) = _readAddress(source, abi.encodeWithSelector(REVENUE_DISTRIBUTOR_SELECTOR));
        if (!ok || wired != address(this)) return false;

        address paired;
        (ok, paired) = _readAddress(tm, abi.encodeCall(ITransmuterPairedRevenue.pairedAsset, ()));
        if (!ok || paired == address(0)) return false;
        (ok, wired) = _readAddress(source, abi.encodeWithSelector(ASSET_SELECTOR));
        return ok && wired == paired;
    }

    function _readAddress(address target, bytes memory callData) private view returns (bool ok, address value) {
        uint256 word;
        (ok, word) = _readWord(target, callData);
        if (!ok || word > type(uint160).max) return (false, address(0));
        value = address(uint160(word));
    }

    function _readTrue(address target, bytes memory callData) private view returns (bool) {
        (bool ok, uint256 word) = _readWord(target, callData);
        return ok && word == 1;
    }

    /// @dev Copies at most one word of returndata, so an adversarial source
    ///      cannot force an unbounded returndata allocation during auth.
    function _readWord(address target, bytes memory callData) private view returns (bool ok, uint256 word) {
        uint256 size;
        assembly ("memory-safe") {
            ok := staticcall(gas(), target, add(callData, 0x20), mload(callData), 0, 0)
            size := returndatasize()
            if and(ok, eq(size, 0x20)) {
                returndatacopy(0, 0, 0x20)
                word := mload(0)
            }
        }
        ok = ok && size == 32;
    }

    // NOTE (supersedes the 2026-07-12 protocol-owner ruling): there is no
    // `BASKET_REVENUE_ASSET` key and no `_pullBasketRevenue` auto-pull any
    // more. Both existed because `Debt.basket.pending_revenue` was a second,
    // independently-accrued interest ledger that had to be MINTED into
    // existence and then keyed under the canonical CDT denom — a key that is
    // not a registered collateral, so the junior/senior legs could never
    // credit it and the disco leg silently swallowed it.
    //
    // Revenue is now COLLECTED, not minted: `Cdp.repay` splits a repayment
    // into principal (burned) and interest (forwarded here as real CDT and
    // attributed per collateral denom via `recordRevenue`), mirroring Rust
    // `credit_burn_rev_msg` (cdp/src/positions.rs:3683-3812). So by the time
    // `distribute(asset)` runs, `epochRevenueAccumulation[asset]` is already
    // populated under REAL collateral keys and needs no pull step.

    // -----------------------------------------------------------------
    // Distribution — quint/organs/revenue_distributor.qnt:165-194
    // -----------------------------------------------------------------

    /// @notice Distribute the accumulated revenue for `asset` per
    ///         `revenueSplit`. When `badDebtActive == true`, the call is a
    ///         no-op and revenue stays in `epochRevenueAccumulation` for
    ///         later sweep (per spec line 171–172).
    /// @dev    Order of operations:
    ///           0. Basket-revenue auto-pull (RDP-15 fix) — when `asset` is
    ///              the canonical CDT key, `_pullBasketRevenue()` realizes
    ///              pending Debt-basket interest into the epoch accumulator
    ///              first (mirrors Rust contract.rs:1000-1014).
    ///           1. Window check (R-8) — revert if window hasn't elapsed.
    ///           2. Reserve carve — `reservePortion` accrues into
    ///              `reserveAccumulation` (auto-drain target).
    ///           3. Zero epoch accumulator BEFORE external calls (R-2 CEI).
    ///           4. seniorPortion → call `transmuter.refillSeniorClaim` (when
    ///              set); the consumed portion flows to the haircut claim,
    ///              the remainder distributes normally via
    ///              `addRevenue(asset, junior=false, ...)`.
    ///           5. juniorPortion → `transmuter.addRevenue(asset, junior=true, ...)`.
    ///           6. discoPortion (or lender-routed share) →
    ///              `discoExcessYield.addExcessYield`.
    ///         BAD_DEBT_WATERFALL.md §5 mandates step 4 BEFORE step 5+6.
    ///
    ///         PORT NOTE: the Rust contract relies on the four ratios summing
    ///         to 1e18 already; this port preserves that invariant via
    ///         `_validateSplit`. As a consequence, computing each portion
    ///         independently against `amount` is equivalent to Rust's
    ///         "carve reserve first, then re-normalize 3-way" formulation
    ///         (RDP-2 verified mathematically).
    /// @custom:cite contracts/revenue-distributor/src/contract.rs:341-465
    function distribute(bytes32 asset) external nonReentrant returns (uint256 distributedTotal) {
        // [STEP D-0 removed: revenue arrives pre-attributed via
        //  `recordRevenue` from the CDP's repay path — see the note above
        //  `distribute`'s section header. `asset` is always a real
        //  collateral denom now, which is what the Transmuter's
        //  `addRevenue` and LtvDisco's pools both require.]
        uint256 amount = epochRevenueAccumulation[asset];
        if (amount == 0) revert ZeroAmount();

        // [STEP D-1: bad-debt gate]
        // While bad debt is active, accumulate-only — leave epoch state
        // untouched and emit the gate event. Per spec lines 171-172.
        // The CDP-driven `absorbFromReserve` cascade owns fulfillment in the
        // port (RDP-11), so we don't auto-route to FulfillBadDebt here.
        if (badDebtActive) {
            emit EpochAccumulated(asset, amount);
            _checkInvariants();
            return 0;
        }
        // [/STEP D-1]

        // [STEP D-2: window throttle (R-8 / RDP-9)]
        // The window is the protocol constant
        // `MembraneConstants.REVENUE_DISPERSAL_WINDOW_S` per Phase O
        // Stream 3.D. `distribute()` reverts until
        // `lastDistributionTime + window` has elapsed — this prevents
        // per-block fragmentation that amplifies rounding-down loss.
        {
            uint64 nextEligibleAt = lastDistributionTime + MembraneConstants.REVENUE_DISPERSAL_WINDOW_S;
            if (block.timestamp < nextEligibleAt) {
                revert WindowNotElapsed(nextEligibleAt);
            }
        }
        // [/STEP D-2]

        // [STEP D-2.1: CEI drain — zero epoch + bump window BEFORE any external
        //  call (recap/founder/credits), R-2/RDP-10. `gross` snapshots the full
        //  epoch revenue for the Distributed event; `amount` is progressively
        //  reduced by recap → founder → split below.]
        uint256 gross = amount;
        epochRevenueAccumulation[asset] = 0;
        lastDistributionTime = uint64(block.timestamp);
        // [/STEP D-2.1]

        // [STEP D-2.2: GLOBAL largest-first hole recap (PORT DIVERGENCE)]
        // While ANY asset has an open haircut hole, 100% of THIS asset's
        // revenue (including the founder 1%) fills the largest open holes first,
        // ACROSS ALL ASSETS, before any normal split or skim — the protocol
        // heals before anyone is paid. Auto-resumes when `totalOutstandingHole
        // == 0` (the Transmuter returns consumed == 0, so this block no-ops).
        // Cross-asset + cross-tranche socialization is intentional; see
        // BAD_DEBT_WATERFALL.md. Same try/catch shape as D-6 so a Transmuter
        // revert can't strand an allowance and doesn't halt distribution.
        uint256 recapConsumed;
        if (address(transmuter) != address(0) && transmuter.totalOutstandingHole() > 0) {
            address tmRecap = address(transmuter);
            cdt.forceApprove(tmRecap, amount);
            try transmuter.refillLargestFirst(amount) returns (uint256 c) {
                recapConsumed = c > amount ? amount : c; // defensive truncation
                if (cdt.allowance(address(this), tmRecap) > 0) {
                    cdt.forceApprove(tmRecap, 0);
                }
                if (recapConsumed > 0) {
                    // Analytics counters (CDT already pulled by the Transmuter).
                    seniorHaircutHeld += recapConsumed;
                    seniorHaircutHeldFor[asset] += recapConsumed;
                    amount -= recapConsumed;
                    emit HoleRecapitalized(asset, recapConsumed, transmuter.totalOutstandingHole());
                }
            } catch {
                cdt.forceApprove(tmRecap, 0);
                emit SeniorRefillFailed(asset, amount);
                recapConsumed = 0;
            }
        }
        // Holes consumed everything → no founder skim, no normal split.
        if (amount == 0) {
            emit Distributed(asset, gross, 0, 0, 0, 0, 0, recapConsumed);
            _checkInvariants();
            return recapConsumed;
        }
        // [/STEP D-2.2]

        // [STEP D-2.5: founder off-the-top skim (PORT-ONLY)]
        // 1% of the POST-RECAP amount, carved BEFORE the 4-way split, while
        // `block.timestamp < founderRevenueExpiry` (strict `<`: the skim is
        // off the same second the founder vest curve completes). Placement:
        // after the recap, so while any hole is open the founder gets 0 (100%
        // of revenue recapitalizes) and only earns 1% of the healed remainder.
        // The senior refill (D-6) then operates on the post-skim senior portion.
        // `feeSplit` floors the founder cut and returns the exact complement
        // (Lean anchor: FeeSplit.fee_split_exact), so
        // founderPortion + amount' == (post-recap amount) exactly.
        uint256 founderPortion;
        if (founderRevenueActive()) {
            (founderPortion, amount) = MembraneMath.feeSplit(MembraneConstants.FOUNDER_REVENUE_RATIO, amount);
        }
        // [/STEP D-2.5]

        // [STEP D-3: compute the four portions]
        // Snapshot ratios into locals (one SLOAD).
        RevenueSplit memory s = revenueSplit;
        uint256 reservePortion = (amount * s.reserve_ratio) / MembraneConstants.DECIMAL_FRACTIONAL;
        uint256 discoPortion = (amount * s.disco_ratio) / MembraneConstants.DECIMAL_FRACTIONAL;
        uint256 juniorPortion = (amount * s.junior_ratio) / MembraneConstants.DECIMAL_FRACTIONAL;
        // Senior absorbs any rounding remainder so the four sum exactly to
        // `amount`. Verified consistent with Rust direction (RDP-20).
        uint256 seniorPortion = amount - reservePortion - discoPortion - juniorPortion;
        // [/STEP D-3]

        // [STEP D-4: reserve accrual]
        // CDT stays in this contract; reserve is drained only via
        // `absorbFromReserve` (BAD_DEBT_WATERFALL.md §1).
        if (reservePortion > 0) {
            reserveAccumulation += reservePortion;
            emit ReserveAccumulated(reservePortion, reserveAccumulation);
        }
        // [/STEP D-4]

        // [STEP D-5: CEI already done at D-2.1 — epoch zeroed + window bumped
        //  BEFORE the recap external call. Nothing to drain here.]

        // [STEP D-5.5: founder skim push (PORT-ONLY)]
        // First external call, AFTER the CEI drain above. PUSH via
        // `safeTransfer` (not approve-then-pull like the tranche credits):
        // FounderRevenue is a passive sweep-vault with no pull hook, and a
        // push cannot re-enter `distribute()` past the `nonReentrant` guard
        // + zeroed epoch.
        if (founderPortion > 0) {
            cdt.safeTransfer(founderRevenueRecipient, founderPortion);
            emit FounderRevenueSkimmed(asset, founderPortion);
        }
        // [/STEP D-5.5]

        // [STEP D-6: senior haircut refill priority (BAD_DEBT_WATERFALL.md §5)]
        // Call BEFORE crediting the senior tranche normally. The consumed
        // portion is the haircut refill held in the Transmuter; the
        // remainder distributes normally via `addRevenue(junior=false)`.
        //
        // WHY before the senior-normal credit: §5.2 specifies the
        // haircut-refill claim is FIFO-prioritized over new senior epoch
        // earnings. Stacked claims drain first; only the residue after the
        // claim is satisfied reaches new-epoch senior stakers.
        uint256 seniorConsumed;
        if (seniorPortion > 0) {
            if (address(transmuter) != address(0)) {
                // PHASE-G: pre-approve the Transmuter for up to `seniorPortion`
                // so its `safeTransferFrom(msg.sender, this, consumed)` pull
                // (Transmuter.sol L654) succeeds. The Transmuter consumes
                // `consumed <= seniorPortion`; any residue allowance is
                // cleared below for defense-in-depth.
                //
                // REMEDIATION (M1-RD-1): wrap the refill call in try/catch
                // so a Transmuter revert (e.g., recursive bad-debt cascade
                // hitting a require, or out-of-gas) cannot leave an
                // outstanding allowance that a subsequent reentrant
                // Transmuter call could drain via `transferFrom`. On revert,
                // clear the allowance unconditionally, emit a diagnostic
                // event, leave the CDT in this contract, and continue
                // distribution.
                address tmRefill = address(transmuter);
                cdt.forceApprove(tmRefill, seniorPortion);
                try transmuter.refillSeniorClaim(asset, seniorPortion) returns (uint256 consumed) {
                    seniorConsumed = consumed;
                    // Clear any leftover allowance — Transmuter only pulled
                    // `seniorConsumed`; the rest of `seniorPortion` was never
                    // spent and should not linger as an outstanding allowance.
                    if (cdt.allowance(address(this), tmRefill) > 0) {
                        cdt.forceApprove(tmRefill, 0);
                    }
                    if (seniorConsumed > seniorPortion) {
                        // Defensive truncation — a misbehaving transmuter cannot
                        // claim more than was offered.
                        seniorConsumed = seniorPortion;
                    }
                    if (seniorConsumed > 0) {
                        // Analytics counters only; the CDT has been pulled out
                        // of this contract by the Transmuter's transferFrom.
                        seniorHaircutHeld += seniorConsumed;
                        seniorHaircutHeldFor[asset] += seniorConsumed;
                    }
                } catch {
                    // M1-RD-1: revert path. Force-clear the allowance so no
                    // residual remains.
                    cdt.forceApprove(tmRefill, 0);
                    emit SeniorRefillFailed(asset, seniorPortion);
                    seniorConsumed = 0;
                }
            } else {
                emit TodoTransmuterUnset(asset, seniorPortion);
            }
        }
        // [/STEP D-6]

        // [STEP D-7: senior remainder credit (RDP-6 fix)]
        // The portion of `seniorPortion` not consumed by the haircut refill
        // routes to the senior tranche normally. Rust source:
        // contracts/transmuter/src/contract.rs:199 (`AddRevenue {junior=false}`).
        //
        // PORT NOTE: we approve+call the Transmuter's `addRevenue`
        // entrypoint (see IPhaseD.ITransmuterAddRevenue). The Transmuter
        // pulls via `safeTransferFrom`; we approve `seniorOut` then call.
        // The held accrual `+= seniorOut` covers BOTH unset (seniorConsumed==0,
        // seniorOut==seniorPortion) AND wired-but-credit-reverted (seniorOut==
        // remainder). The `&&` short-circuit guards `_creditTrancheRevenue`
        // against being called with `transmuter == address(0)`.
        uint256 seniorOut = seniorPortion - seniorConsumed;
        // SEV-4 fix: track what each leg actually DELIVERED, leg by leg.
        // `distributedTotal` used to sum the intended portions even when a
        // sink was unwired or reverted and the CDT was merely parked in the
        // held* accumulators — overstating distribution to any caller that
        // trusted the return value.
        uint256 deliveredSenior;
        if (seniorOut > 0) {
            if (
                address(transmuter) != address(0)
                    && _creditTrancheRevenue(
                        asset,
                        seniorOut,
                        /*junior=*/
                        false
                    )
            ) {
                emit SeniorCredited(asset, seniorOut);
                deliveredSenior = seniorOut;
            } else {
                // Unset, or the credit reverted (TrancheCreditFailed already
                // emitted, allowance cleared). Hold the CDT for `flushHeld`.
                heldTransmuterSeniorFor[asset] += seniorOut;
                _noteHeldAsset(asset);
                emit TodoSeniorCreditUnset(asset, seniorOut);
            }
        }
        // [/STEP D-7]

        // [STEP D-8: junior credit (RDP-7 fix)]
        // Rust source: contracts/transmuter/src/contract.rs:199
        // (`AddRevenue {junior=true}`). The junior tranche absorbs first in
        // the bad-debt waterfall, so its credit is independent of the
        // haircut refill.
        uint256 deliveredJunior;
        if (juniorPortion > 0) {
            if (
                address(transmuter) != address(0)
                    && _creditTrancheRevenue(
                        asset,
                        juniorPortion,
                        /*junior=*/
                        true
                    )
            ) {
                emit JuniorCredited(asset, juniorPortion);
                deliveredJunior = juniorPortion;
            } else {
                // Unset, or the credit reverted. Hold for `flushHeld`.
                heldTransmuterJuniorFor[asset] += juniorPortion;
                _noteHeldAsset(asset);
                emit TodoJuniorCreditUnset(asset, juniorPortion);
            }
        }
        // [/STEP D-8]

        // [STEP D-9: disco credit] The disco-portion routes unconditionally
        //         to Disco. The lender-pool branch is deleted (see RevDist
        //         lender-pool cleanup remediation note at the top of this
        //         file): lenders are not a separate revenue destination in
        //         this port. When the Disco contract is unwired, the CDT
        //         remains in this contract pending the post-deploy wiring.
        // BUGFIX (disco approve/transfer mismatch): `LtvDisco.addExcessYield`
        // PULLS its input via `safeTransferFrom(msg.sender, this, amount)`
        // (LtvDisco.sol:1326) — exactly like the Transmuter credit hooks. The
        // old code did `safeTransfer(disco, x)` AND then called `addExcessYield`,
        // so the real Disco would pull a SECOND `x` it had no allowance for —
        // a revert in production, masked in tests by a mock that didn't pull
        // (the mock-tautology blindspot). `_creditDisco` now approves-then-calls,
        // mirroring `_creditTrancheRevenue`. Reentrancy is blocked by the
        // contract-level `nonReentrant` on `distribute()`.
        uint256 deliveredDisco;
        if (discoPortion > 0) {
            if (address(discoExcessYield) != address(0) && _creditDisco(asset, discoPortion)) {
                // DiscoCredited emitted inside _creditDisco.
                deliveredDisco = discoPortion;
            } else {
                // Unset, or the credit reverted (allowance cleared). Hold it.
                heldDiscoFor[asset] += discoPortion;
                _noteHeldAsset(asset);
                emit TodoDiscoUnset(asset, discoPortion);
            }
        }
        // [/STEP D-9]

        // [STEP D-10: emit Distributed event + compute return value]
        // `totalAmount` stays GROSS (pre-skim) — unchanged ABI/semantics;
        // the founder skim is the additive `FounderRevenueSkimmed` event.
        emit Distributed(
            asset, gross, reservePortion, discoPortion, juniorPortion, seniorPortion, seniorConsumed, recapConsumed
        );

        // The "distributed total" returned excludes the reserve (which stays
        // in the contract awaiting auto-drain) AND anything parked in the
        // held* accumulators. REMEDIATION (SEV-4, distributedTotal
        // overstatement): only legs that PHYSICALLY ROUTED count — a portion
        // whose sink was unwired or reverted is still sitting in this
        // contract and reporting it as distributed was a lie to every
        // caller of the return value. recapConsumed / seniorConsumed were
        // pulled by the Transmuter and founderPortion was pushed
        // unconditionally, so those three are delivered by construction.
        distributedTotal =
            recapConsumed + deliveredJunior + deliveredSenior + deliveredDisco + seniorConsumed + founderPortion;
        // [/STEP D-10]
        _checkInvariants();
    }

    // -----------------------------------------------------------------
    // Reserve auto-drain — BAD_DEBT_WATERFALL.md §1
    // -----------------------------------------------------------------

    /// @notice Drain up to `amount` of CDT from `reserveAccumulation` and
    ///         burn it against `pending_bad_debt`.
    /// @dev    Callable ONLY by `cdpContract`. The Rust `WithdrawReserve`
    ///         operator action is removed in the port; reserve has exactly
    ///         one exit path. Per BAD_DEBT_WATERFALL.md §1.
    ///
    ///         AUDIT R-5: clamps `absorbed` to `cdt.balanceOf(this)` so a
    ///         virtually-inflated `reserveAccumulation` cannot DoS the burn.
    ///         (R-1 already closed the inflation path; this is
    ///         defense-in-depth.)
    /// @return absorbed `min(amount, reserveAccumulation, cdt.balanceOf(this))`.
    function absorbFromReserve(uint256 amount) external onlyCdp nonReentrant returns (uint256 absorbed) {
        // [STEP AR-1: pick min of requested vs reserve counter]
        absorbed = amount > reserveAccumulation ? reserveAccumulation : amount;
        // [/STEP AR-1]

        // [STEP AR-2: cap by actual CDT balance (R-5 defense-in-depth)]
        // If `reserveAccumulation` exceeds the actual CDT balance (which
        // should never happen post R-1 fix, but defense-in-depth), bound
        // the burn to what's physically present.
        uint256 bal = cdt.balanceOf(address(this));
        if (absorbed > bal) {
            absorbed = bal;
        }
        // [/STEP AR-2]

        if (absorbed > 0) {
            // [STEP AR-3: state update + burn]
            // Decrement the counter first, then burn — the burn doesn't
            // re-enter (it's the protocol CDT), but conservative ordering
            // keeps the post-state consistent if a future CDT upgrade adds
            // hooks.
            reserveAccumulation -= absorbed;
            IMintableBurnableERC20(address(cdt)).burn(address(this), absorbed);
            emit ReserveAbsorbed(absorbed, reserveAccumulation);
            // [/STEP AR-3]
        }
        _checkInvariants();
    }

    /// @notice Drain up to `amount` of this asset's PENDING (undistributed)
    ///         epoch revenue and burn it against bad debt. CDP-only.
    /// @dev    PORT DIVERGENCE (BAD_DEBT_WATERFALL.md "revenue stops"): the
    ///         bad-debt cascade taps each tranche's pending revenue share
    ///         BEFORE slashing that tranche's capital, so yield is lost before
    ///         principal. Same drain-and-burn shape as `absorbFromReserve`.
    ///
    ///         The CALLER (`Cdp._absorbBadDebt`) is responsible for capping
    ///         `amount` to the recipient's ratio share, computed from a single
    ///         `epochRevenueAccumulation(asset)` snapshot so the three
    ///         sequential stops don't shrink each other's base. This function's
    ///         own safety bound is the total pending pool (and the live CDT
    ///         balance, R-5 defense-in-depth).
    /// @return absorbed `min(amount, epochRevenueAccumulation[asset], balanceOf(this))`.
    function absorbFromPendingRevenue(bytes32 asset, uint256 amount)
        external
        onlyCdp
        nonReentrant
        returns (uint256 absorbed)
    {
        uint256 pending = epochRevenueAccumulation[asset];
        absorbed = amount > pending ? pending : amount;

        uint256 bal = cdt.balanceOf(address(this));
        if (absorbed > bal) {
            absorbed = bal;
        }

        if (absorbed > 0) {
            // Decrement the epoch counter first, then burn — mirrors
            // `absorbFromReserve` ordering. Both `epochRevenueAccumulation`
            // and the CDT balance drop by `absorbed`, preserving the
            // `balanceOf >= reserveAccumulation + Σ epoch + held` invariant.
            epochRevenueAccumulation[asset] -= absorbed;
            IMintableBurnableERC20(address(cdt)).burn(address(this), absorbed);
            emit PendingRevenueAbsorbed(asset, absorbed, epochRevenueAccumulation[asset]);
        }
        _checkInvariants();
    }

    // -----------------------------------------------------------------
    // Bad-debt-active toggle — quint/organs/revenue_distributor.qnt:261-282
    // -----------------------------------------------------------------

    /// @notice CDP-only toggle for the bad-debt gate. While true, all
    ///         revenue routes into `epochRevenueAccumulation` for later
    ///         sweep instead of distributing.
    // REENTRANCY: intra-protocol callback gated by onlyCdp; nonReentrant would deadlock the cascade
    function toggleBadDebtFulfillment(bool active) external onlyCdp {
        badDebtActive = active;
        emit BadDebtToggled(active);
        _checkInvariants();
    }

    // -----------------------------------------------------------------
    // Owner / governance admin
    // -----------------------------------------------------------------

    /// @notice One-shot cross-organ wiring (Phase O Stream 3.A + 3.D).
    ///         Owner-only, callable exactly once. The legacy
    ///         `setCdpContract` / `setTransmuter` / `setDiscoExcessYield`
    ///         setters were deleted in 3.A; `setLendersFor` deleted in
    ///         3.D — replaced by the autonomous `lendingPool` view.
    /// @dev    REQUIRED: `cdpContract_` (CDP is the senior cascade peer).
    ///         OPTIONAL: `discoExcessYield_`, `transmuter_` (graceful no-op
    ///         when zero — RevenueDistributor skips the corresponding wing
    ///         of the four-way split). The legacy `lendingPool_` arg is
    ///         deleted (see RevDist lender-pool cleanup note).
    function initialize(address cdpContract_, address discoExcessYield_, address transmuter_) external onlyOwner {
        if (_initialized) revert AlreadyInitialized();
        if (cdpContract_ == address(0)) revert ZeroAddress();

        address prevCdp = cdpContract;
        cdpContract = cdpContract_;
        emit CdpContractUpdated(prevCdp, cdpContract_);

        address prevTransmuter = address(transmuter);
        transmuter = ITransmuterRefill(transmuter_);
        emit TransmuterUpdated(prevTransmuter, transmuter_);

        address prevDisco = address(discoExcessYield);
        discoExcessYield = IDiscoExcessYield(discoExcessYield_);
        emit DiscoExcessYieldUpdated(prevDisco, discoExcessYield_);

        _initialized = true;
        emit Initialized(msg.sender);
        _checkInvariants();
    }

    // REMEDIATION (RevDist lender-pool cleanup): the `lendersFor(asset)`
    // view + the `LendingPoolUpdated` event + the test-compat 3-arg
    // `initialize` shim are deleted. The disco-portion now routes
    // unconditionally to Disco; there is no separate lender destination.

    /// @notice ABI back-compat view for the (now constant) dispersal window.
    /// @dev    REMEDIATION (Phase O Stream 3.D): the underlying storage
    ///         slot + `setRevenueDispersalWindow` setter are gone; the
    ///         window is `MembraneConstants.REVENUE_DISPERSAL_WINDOW_S`.
    ///         Existing integrators continue to call `.revenueDispersalWindowS()`
    ///         on the contract address and read the live cadence.
    function revenueDispersalWindowS() external pure returns (uint64) {
        return MembraneConstants.REVENUE_DISPERSAL_WINDOW_S;
    }

    /// @notice True while the PORT-ONLY founder skim (STEP D-2.5) is live:
    ///         recipient wired, not turned off by the founder, and
    ///         `block.timestamp < founderRevenueExpiry`.
    function founderRevenueActive() public view returns (bool) {
        return founderRevenueRecipient != address(0) && !founderSkimOff && block.timestamp < founderRevenueExpiry;
    }

    /// @notice PORT-ONLY: turn the founder skim off or back on. Callable
    ///         only by `founderRevenueRecipient` (the FounderRevenue vault,
    ///         whose owner is the founder). Idempotent. Turning it on never
    ///         extends the skim: the rate and `founderRevenueExpiry` are
    ///         immutable. Revenue distributed while it is off is split with
    ///         no skim and is not owed to the founder later.
    function setFounderSkimOff(bool off) external {
        if (msg.sender != founderRevenueRecipient) revert NotAuthorized(msg.sender);
        founderSkimOff = off;
        emit FounderSkimOffSet(off);
    }

    // REMEDIATION (Phase O Stream 3.D — `setRevenueDispersalWindow`
    // deletion). The dispersal window is now the protocol-level constant
    // `MembraneConstants.REVENUE_DISPERSAL_WINDOW_S`. To change it,
    // redeploy and run Stream-3.B migration.

    /// @notice Toggle `source` membership in the `recordRevenue` allowlist.
    /// @dev    R-1 / RDP-1 remediation. The CDP is always allowed implicitly
    ///         (no need to register it here). The Debt, Auction, and
    ///         Acquisition organs are the expected members; coordinate with
    ///         the CDP-cluster agent for the canonical address list.
    function setRevenueSource(address source, bool allowed) external onlyOwner {
        if (source == address(0)) revert ZeroAddress();
        revenueSources[source] = allowed;
        emit RevenueSourceSet(source, allowed);
        _checkInvariants();
    }

    /// @notice Toggle a source's access to the paired-revenue bypass path.
    /// @dev Independent from `revenueSources`, preserving the existing CDT
    ///      `recordRevenue` authorization and accounting contract.
    function setTransmuterOnlyRevenueSource(address source, bool allowed) external onlyOwner {
        if (source == address(0)) revert ZeroAddress();
        transmuterOnlyRevenueSources[source] = allowed;
        emit TransmuterOnlyRevenueSourceSet(source, allowed);
        _checkInvariants();
    }

    /// @inheritdoc MembraneAccessControl
    /// @dev Timelocked-only field: `revdist.split`. Decoded as `RevenueSplit`.
    function _applyConfigChange(bytes32 fieldId, bytes memory newValue) internal override {
        if (fieldId == bytes32("revdist.split")) {
            RevenueSplit memory ns = abi.decode(newValue, (RevenueSplit));
            _validateSplit(ns);
            revenueSplit = ns;
            emit SplitUpdated(ns.disco_ratio, ns.junior_ratio, ns.senior_ratio, ns.reserve_ratio);
        } else {
            revert UnknownConfigField(fieldId);
        }
        _checkInvariants();
    }

    // -----------------------------------------------------------------
    // Internals
    // -----------------------------------------------------------------

    /// @notice Approve + invoke the per-tranche credit hook on the Transmuter.
    /// @param  asset   per-collateral key.
    /// @param  amount  CDT amount to push (non-zero).
    /// @param  junior  true → junior tranche, false → senior tranche.
    /// @return success true on a successful credit; false if the Transmuter
    ///                  call reverted (allowance was force-cleared,
    ///                  `TrancheCreditFailed` was emitted, CDT stays here).
    /// @dev    PORT NOTE: the Rust contract used `Bank::Send` (Cosmos transfer)
    ///         + the Transmuter's `AddRevenue` handler. The EVM port grants a
    ///         scoped allowance and lets the Transmuter pull. The allowance
    ///         is set to exactly `amount` and consumed in the same call.
    ///
    ///         REMEDIATION (M1-RD-1): the call is now wrapped in try/catch.
    ///         If the Transmuter reverts, the outer try-catch unwind would
    ///         normally undo the allowance set, but if the failure happens
    ///         AFTER the Transmuter has already pulled some allowance (e.g.,
    ///         recursive cascade), residual approval could be exploited by
    ///         a follow-on reentrant call. We force-clear the allowance in
    ///         the catch branch unconditionally for defense-in-depth.
    function _creditTrancheRevenue(bytes32 asset, uint256 amount, bool junior) internal returns (bool success) {
        // forceApprove sets the allowance to exactly `amount` regardless of
        // prior residue — safest for non-standard ERC20 (USDT) plus our
        // protocol-owned CDT. The Transmuter pulls via safeTransferFrom on
        // the call.
        address tm = address(transmuter);
        cdt.forceApprove(tm, amount);
        try ITransmuterAddRevenue(tm).addRevenue(asset, junior, amount) {
            success = true;
        } catch {
            // M1-RD-1: force-clear allowance on revert.
            cdt.forceApprove(tm, 0);
            emit TrancheCreditFailed(asset, junior, amount);
            return false;
        }
        // Defense-in-depth: clear any residual allowance on success.
        if (cdt.allowance(address(this), tm) > 0) {
            cdt.forceApprove(tm, 0);
        }
    }

    /// @notice Credit the Disco sink via approve-then-pull, mirroring
    ///         `_creditTrancheRevenue`. `LtvDisco.addExcessYield` pulls via
    ///         `safeTransferFrom`, so we grant a scoped allowance — NOT a
    ///         pre-transfer (the old transfer-then-call double-paid / reverted).
    /// @return success true on a successful credit; false if the call reverted
    ///                 (allowance force-cleared, `DiscoCreditFailed` emitted).
    function _creditDisco(bytes32 asset, uint256 amount) internal returns (bool success) {
        address d = address(discoExcessYield);
        cdt.forceApprove(d, amount);
        try discoExcessYield.addExcessYield(asset, amount) {
            success = true;
            if (cdt.allowance(address(this), d) > 0) {
                cdt.forceApprove(d, 0);
            }
            emit DiscoCredited(asset, amount);
        } catch {
            cdt.forceApprove(d, 0);
            emit DiscoCreditFailed(asset, amount);
            return false;
        }
    }

    // -----------------------------------------------------------------
    // Held-revenue flush — sub-sink wiring + flush-on-wire
    // -----------------------------------------------------------------

    /// @notice Record `asset` in the enumerable held-asset set (deduped).
    function _noteHeldAsset(bytes32 asset) internal {
        if (!_heldAssetKnown[asset]) {
            _heldAssetKnown[asset] = true;
            _heldAssets.push(asset);
        }
    }

    /// @notice Push any Transmuter-held revenue for `asset` to the wired
    ///         Transmuter: haircut-refill FIFO priority, then the senior
    ///         remainder, then junior. Resilient — a reverting sink leaves the
    ///         unflushable portion held (re-credited to the ledger) for retry.
    function _flushTransmuterAsset(bytes32 asset) internal returns (uint256 flushed) {
        address tm = address(transmuter);
        if (tm == address(0)) return 0;

        uint256 heldSenior = heldTransmuterSeniorFor[asset];
        if (heldSenior > 0) {
            heldTransmuterSeniorFor[asset] = 0; // CEI; residue re-held below
            uint256 consumed;
            cdt.forceApprove(tm, heldSenior);
            try transmuter.refillSeniorClaim(asset, heldSenior) returns (uint256 c) {
                consumed = c > heldSenior ? heldSenior : c;
                if (cdt.allowance(address(this), tm) > 0) {
                    cdt.forceApprove(tm, 0);
                }
                if (consumed > 0) {
                    seniorHaircutHeld += consumed;
                    seniorHaircutHeldFor[asset] += consumed;
                    flushed += consumed;
                }
                uint256 remainder = heldSenior - consumed;
                if (remainder > 0) {
                    if (_creditTrancheRevenue(
                            asset,
                            remainder,
                            /*junior=*/
                            false
                        )) {
                        emit SeniorCredited(asset, remainder);
                        flushed += remainder;
                    } else {
                        heldTransmuterSeniorFor[asset] += remainder; // re-hold remainder
                    }
                }
            } catch {
                cdt.forceApprove(tm, 0);
                heldTransmuterSeniorFor[asset] = heldSenior; // restore full
                emit SeniorRefillFailed(asset, heldSenior);
            }
        }

        uint256 heldJunior = heldTransmuterJuniorFor[asset];
        if (heldJunior > 0) {
            heldTransmuterJuniorFor[asset] = 0;
            if (_creditTrancheRevenue(
                    asset,
                    heldJunior,
                    /*junior=*/
                    true
                )) {
                emit JuniorCredited(asset, heldJunior);
                flushed += heldJunior;
            } else {
                heldTransmuterJuniorFor[asset] = heldJunior; // re-hold
            }
        }
    }

    /// @notice Push any Disco-held revenue for `asset` to the wired Disco sink.
    ///         Resilient — a reverting sink leaves the CDT held for retry.
    function _flushDiscoAsset(bytes32 asset) internal returns (uint256 flushed) {
        if (address(discoExcessYield) == address(0)) return 0;
        uint256 held = heldDiscoFor[asset];
        if (held == 0) return 0;
        heldDiscoFor[asset] = 0;
        if (_creditDisco(asset, held)) {
            flushed = held;
        } else {
            heldDiscoFor[asset] = held; // re-hold
        }
    }

    /// @notice Permissionless crank: flush all held revenue for `asset` to its
    ///         now-wired sinks. Safe to call by anyone — it only moves protocol
    ///         CDT to the canonical protocol sinks. Returns the amount flushed.
    function flushHeld(bytes32 asset) public nonReentrant returns (uint256 flushed) {
        flushed = _flushTransmuterAsset(asset) + _flushDiscoAsset(asset);
        if (flushed > 0) {
            emit HeldRevenueFlushed(asset, flushed);
        }
        _checkInvariants();
    }

    /// @notice The enumerable set of assets that have ever accrued held revenue.
    function heldAssets() external view returns (bytes32[] memory) {
        return _heldAssets;
    }

    // -----------------------------------------------------------------
    // Sub-sink wiring (SET-ONCE) — closes the post-deploy wiring gap
    // -----------------------------------------------------------------

    /// @notice Wire the Transmuter AFTER deploy, then flush all held senior +
    ///         junior revenue to it. SET-ONCE: reverts if already wired (see
    ///         `SinkAlreadyWired`). For the deploy-time-ready case, `initialize`
    ///         still wires it; this is the deferred-wiring path.
    /// @dev    The auto-flush loop is bounded by the held-asset count and is
    ///         resilient — a reverting Transmuter leaves the unflushable portion
    ///         held for a later `flushHeld` retry rather than bricking the wire.
    function setTransmuter(address transmuter_) external onlyOwner nonReentrant {
        if (transmuter_ == address(0)) revert ZeroAddress();
        if (address(transmuter) != address(0)) revert SinkAlreadyWired();
        emit TransmuterUpdated(address(transmuter), transmuter_);
        transmuter = ITransmuterRefill(transmuter_);
        uint256 n = _heldAssets.length;
        for (uint256 i = 0; i < n; i++) {
            _flushTransmuterAsset(_heldAssets[i]);
        }
        _checkInvariants();
    }

    /// @notice Wire the Disco sink AFTER deploy, then flush all held disco
    ///         revenue to it. SET-ONCE (see `setTransmuter`).
    function setDiscoExcessYield(address disco_) external onlyOwner nonReentrant {
        if (disco_ == address(0)) revert ZeroAddress();
        if (address(discoExcessYield) != address(0)) revert SinkAlreadyWired();
        emit DiscoExcessYieldUpdated(address(discoExcessYield), disco_);
        discoExcessYield = IDiscoExcessYield(disco_);
        uint256 n = _heldAssets.length;
        for (uint256 i = 0; i < n; i++) {
            _flushDiscoAsset(_heldAssets[i]);
        }
        _checkInvariants();
    }

    // -----------------------------------------------------------------
    // Internal — validate the split invariant
    // -----------------------------------------------------------------

    /// @dev Post-op runtime invariant guard. Cheap predicates only — no
    ///      unbounded iteration. Called as the LAST line of every
    ///      state-changing external. Per the PHASE-N1 directive, the
    ///      contract no longer relies on Foundry-only invariant runs.
    function _checkInvariants() private view {
        RevenueDistributorInvariants.Config memory c;
        c.owner = owner;
        c.governance = governance;
        c.revenue_split = RevenueDistributorInvariants.RevenueSplit({
            disco_ratio: revenueSplit.disco_ratio,
            junior_ratio: revenueSplit.junior_ratio,
            senior_ratio: revenueSplit.senior_ratio,
            reserve_ratio: revenueSplit.reserve_ratio
        });

        if (!RevenueDistributorInvariants.inv_split_sums_to_one(c)) {
            revert InvariantViolation_inv_split_sums_to_one();
        }
        if (!RevenueDistributorInvariants.inv_owner_governance_distinct(c)) {
            revert InvariantViolation_inv_owner_governance_distinct();
        }
        if (!RevenueDistributorInvariants.inv_no_unilateral_capital_loss_path_RD(c)) {
            revert InvariantViolation_inv_no_unilateral_capital_loss_path_RD();
        }

        // inv_failed_distributions_nonneg + inv_reserve_nonneg are
        // tautologies for `uint256` storage but we evaluate them for
        // port-symmetry with the Quint spec.
        if (!RevenueDistributorInvariants.inv_failed_distributions_nonneg(int256(0))) {
            revert InvariantViolation_inv_failed_distributions_nonneg();
        }
        if (!RevenueDistributorInvariants.inv_reserve_nonneg(int256(reserveAccumulation))) {
            revert InvariantViolation_inv_reserve_nonneg();
        }
        // NOTE: inv_window_monotone is `lastDistributionTime >= 0` — a
        // tautology for uint64; the library returns true unconditionally.
        // Skipped to save a function call.
        // NOTE: inv_revenue_conserved + inv_haircut_refill_monotone +
        // inv_distribute_conservation require per-asset routing ledgers
        // that the port does not materialise on-chain — they are
        // test-only handler invariants.
        // NOTE: inv_promises_nonneg + inv_distribution_prop_subset_of_promises
        // are tagged structural / ghost (return true unconditionally in
        // the library). Skipped.
    }

    function _validateSplit(RevenueSplit memory s) internal pure {
        // PARITY: the only Rust constraint on the revenue split is
        // `split_sums_to_one` (`quint/organs/revenue_distributor.qnt:110`,
        // enforced in `init` and `UpdateConfig:315`). An earlier port build
        // additionally capped each component at MAX_REVDIST_PERCENTAGE (50%),
        // but that constant governs the Transmuter's
        // `revenue_distributor_fee_percentage` (`transmuter.qnt:1408`), NOT the
        // split — so the per-component cap was a port-introduced
        // over-restriction and has been removed to match the source spec.
        // Governance may concentrate the split arbitrarily (e.g. junior 64%);
        // the sole constraint is that the four ratios sum to 1e18.
        uint256 sum = s.disco_ratio + s.junior_ratio + s.senior_ratio + s.reserve_ratio;
        if (sum != MembraneConstants.DECIMAL_FRACTIONAL) {
            revert SplitDoesNotSumToOne(sum);
        }
    }
}
