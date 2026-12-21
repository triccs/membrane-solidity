// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";

import {MembraneAccessControl} from "./lib/AccessControl.sol";
import {MembraneConstants} from "./lib/Constants.sol";
import {MembraneMath} from "./lib/Math.sol";
import {MembraneDeploymentDefaults} from "./lib/DeploymentDefaults.sol";
import {CdpInternal} from "./lib/CdpInternal.sol";
import {CdpInvariants} from "./invariants/CdpInvariants.sol";
import {Tokenfactory, IMintableBurnableERC20} from "./lib/Tokenfactory.sol";
import {DecimalNormalizer} from "./lib/DecimalNormalizer.sol";

import {Collateral} from "./Collateral.sol";
import {Debt} from "./Debt.sol";
import {SystemDiscounts} from "./SystemDiscounts.sol";
import {IPointsDebtSource, IPointsAwardable, PointsSystem} from "./PointsSystem.sol";
// Oracle is imported indirectly via the IOracleMin interface above; the
// concrete `Oracle` contract conforms to IOracleMin in production. We
// avoid the direct dependency to keep the test surface mock-friendly.
import {
    ICdpAuctionShortfallHandler,
    ICdpView,
    IRevDistReserveAbsorber,
    IRevDistRecordRevenue,
    ILtvDiscoQueueAuction,
    ITransmuterJuniorAbsorber,
    ITransmuterSeniorAbsorber,
    ITransmuterTrancheView,
    ILiquidationEngine
} from "./interfaces/IPhaseD.sol";
import {IAvoidanceRateSource} from "./interfaces/IAvoidanceRateSource.sol";
import {IFixedRateDebt} from "./interfaces/IFixedRateDebt.sol";
import {ILiquidityStressIndex} from "./LiquidityStressController.sol";
import {IDeployableVenue} from "./interfaces/IDeployableVenue.sol";
import {AssetFreezeList} from "./lib/AssetFreezeList.sol";
import {SeizureTransfer} from "./lib/SeizureTransfer.sol";
import {ISellWallRouter} from "./interfaces/ISellWallRouter.sol";
import {IPositionCustody} from "./lib/PositionCustody.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";

/// @title  IERC20DecimalsMin
/// @notice Minimal `decimals()` probe for supply-cap unit normalization.
///         Duck-typed against arbitrary collateral ERC20s (same shape as
///         LtvDisco's `IERC20DecimalsLite`; classified `external` in
///         scripts/selector-conformance.json).
interface IERC20DecimalsMin {
    function decimals() external view returns (uint8);
}

/// @title  IOracleMin
/// @notice Minimal Oracle surface CDP consumes. Lets tests inject a mock
///         without standing up the full Uniswap V3 TWAP pipeline.
interface IOracleMin {
    function getPrice(bytes32 asset) external view returns (uint256 price, uint256 timestamp);
    function isPriceSafe(bytes32 asset) external view returns (bool);
}

/// @title  ITransmuterPegSwap
/// @notice Minimal Transmuter surface the CDP calls into for the peg-debt
///         post-mint swap. Mirrors the on-chain `Transmuter.transmute`
///         signature (`bool cdtIn, uint256 amount, address recipient`).
/// @dev    The CDP holds CDT after `mintBorrow`, sets `cdtIn = true`, and
///         points `recipient` at the borrower so the swapped USDC lands
///         in their wallet without a second hop.
///
///         Rust ref: positions.rs:1740-1753 — peg_debt path emits a
///         `Transmute { recipient: Some(info.sender) }` message after the
///         mint.
interface ITransmuterPegSwap {
    function transmute(bool cdtIn, uint256 amount, address recipient)
        external
        returns (uint256 received, uint256 fee);

}

interface ITransmuterCarryDraw {
    function drawCarryForVault(address vault, uint256 cdtIn) external returns (uint256 pairedOut);
}

interface ICuratorAllocatorCoverage {
    function principalOf(address user, address vault) external view returns (uint256);
    function cdp() external view returns (address);
    function previewInitialCarrySplit(address vault, uint256 canonicalAmount)
        external
        view
        returns (uint256 retainedCdt, uint256 convertedCdt);
    function finalizeInitialCarryAllocation(
        uint256 positionId,
        address user,
        address vault,
        uint256 pairedAssets,
        uint256 retainedCdt,
        uint256 canonicalPrincipal
    ) external returns (uint256 shares);
}


/// @title  Cdp
/// @notice Solidity port of `specs/quint/organs/cdp.qnt`, plus the May 2026
///         audit remediation pass against `audit/Cdp-findings.md` (security)
///         and `audit/Cdp-parity.md` (Rust parity).
///
/// @dev    Cross-organ integrations:
///         - Collateral.sol (Phase B): per-asset LTV + onboarding window.
///         - Debt.sol (Phase B): `mintBorrow`, `recordAccruedInterest`,
///           `settleRevenue`. (`takeRevenue` DELETED — revenue is no longer
///           minted; the interest slice of each repayment is forwarded to the
///           RevenueDistributor as real CDT from `repay`.)
///         - SystemDiscounts.sol (Phase C): `getDiscountFor` discount curve.
///         - RevenueDistributor.sol (Phase C): step 1 of bad-debt cascade.
///         - LtvDisco / Transmuter / LiquidationEngine: cross-organ surface
///           via `IPhaseD.sol`.
///         - Oracle.sol (Phase B): trusted price source.
///         - Tokenfactory: CDT mint/burn + collateral pull/push.
///
///         Audit remediation map (May 2026):
///         - C-1 / C-2 / C-5 — Tokenfactory transfers wired in deposit,
///           repay, closePosition, withdraw, increaseDebt.
///         - C-3 — caller-supplied prices REMOVED; `_resolvePrices()` reads
///           from the trusted `Oracle` set via `setOracle`.
///         - C-4 — `accrue(elapsed)` parameter REMOVED; elapsed derived
///           internally from `basket.last_accrued`.
///         - C-6 — `liquidate` mutates per-position state under the
///           engine's view; LiquidationEngine sets the residual via
///           `recordPendingBadDebt`.
///         - C-7 — `nonReentrant` on every state-changing entrypoint.
///         - Parity C-2 / C-3 / F — frozen-basket guard added on `repay`
///           and `accrue`; the basket also writes `FREEZE_TIMER` and
///           enforces the 1-hour post-unfreeze liquidation grace.
///         - Parity C-5 — `Oracle.isPriceSafe` consulted per asset on
///           withdraw / increaseDebt / liquidate.
///         - Parity C-6 — supply-cap ratio enforced post-mutation.
///         - Parity D — `rates.rs` accrual ported via `_accruePosition`.
///           REMEDIATION (Q85 / R58, owner 2026-11-13 "All debt is supposed
///           to float except fixed rates"): floating principal accrues from
///           ONE cumulative index of the smoothed rate (`rateIndex`), as
///           Rust does with its rate indexes (rates.rs:427-431, :806-838).
///           A segment no longer stores a draw-day rate.
///           See docs/Q85-FLOATING-DEBT-DESIGN.md.
///         - M-1 — `_assertCollateralRateAlignment` now reads
///           `Debt.basket().pending_revenue` instead of the dead
///           `pendingRevenue` storage.
///         - M-5 — `debtMinimum` enforced post-decrement on repay / close.
///         - M-6 — withdraw splices zero-amount collateral entries.
///         - M-7 — `closePosition` accepts `borrowAsset` and decrements
///           `totalBorrowedAgainstAsset` / `supplyCaps[].debt_total`.
/// @notice F1 — minimal view of the LiquidationEngine's stashed settlement
///         result, read by CDP after `engine.liquidate()` returns to settle the
///         position (reduce-not-zero) without a reentrant callback.
interface ILiquidationEngineResult {
    function lastLiquidationResult()
        external
        view
        returns (
            uint256 positionId,
            address owner,
            uint256 debtRepaid,
            bool fullyLiquidated,
            bool valid,
            bool timerOnly,
            bytes32[] memory remainingDenoms,
            uint256[] memory remainingAmounts
        );
}

/// @notice The one call CDP makes INTO the Auction organ for the blacklist
///         pipeline, so a discovered freeze hands itself off in the same
///         transaction instead of waiting for a keeper that has no reason to
///         show up. Deliberately a one-method view of `Auction` rather than the
///         full ABI — CDP must not grow a general auction-driving surface.
/// @dev    PORT NOTE: net-new, no Quint parity.
interface IBlacklistAuctionStarter {
    function startBlacklistAuction(uint256 positionId) external;
}

contract Cdp is MembraneAccessControl, ReentrancyGuard, ICdpAuctionShortfallHandler, ICdpView, IFixedRateDebt {

    // -----------------------------------------------------------------
    // Constants — cdp.qnt:35-40
    // -----------------------------------------------------------------

    /// @notice cdp.qnt:35 — per-user position cap.
    uint256 public constant MAX_POSITIONS_AMOUNT = 9;

    /// @notice Per-position collateral-asset cap (owner ruling 2026-08-19).
    ///         Previously UNBOUNDED — `collateral_assets` grew by unchecked
    ///         push, so every per-asset loop (`_resolvePrices`, accrual,
    ///         the points volatility check) inherited unbounded iteration.
    uint256 public constant MAX_COLLATERAL_ASSETS = 9;

    /// @notice cdp.qnt:36 — per-position affiliate cap.
    uint256 public constant AFFILIATE_LIMIT_PER_POS = 3;

    /// @notice cdp.qnt:37 — bad-debt caller fee (1%, DECIMAL_FRACTIONAL).
    uint256 public constant BAD_DEBT_CALLER_FEE = 1e16;

    /// @notice Post-unfreeze grace before liquidations are re-enabled.
    /// @dev    Rust `liquidations.rs:73-82` — 1 hour. Borrowers get a
    ///         window to top-up / repay before keepers can swing in.
    uint256 public constant POST_FREEZE_LIQUIDATION_GRACE_S = 1 hours;

    /// @notice Peg target for the CPC (credit-price-rate controller).
    /// @dev    REMEDIATION (Phase O Stream 3.D — `setCpcTargetCreditPrice`
    ///         deletion): the peg target is the CDT denomination's intrinsic
    ///         design point (`DECIMAL_FRACTIONAL == 1.0`) and is therefore a
    ///         compile-time constant. Previously a setter let owner/governance
    ///         retarget the peg, but altering the peg out-of-band is a
    ///         protocol-design change not a runtime parameter, so the setter
    ///         is deleted along with the underlying storage. The CPC
    ///         continues to compare `creditPriceForController(...)` against
    ///         this target during `_refreshAdaptiveRate`.
    uint256 public constant CPC_TARGET_CREDIT_PRICE = MembraneConstants.DECIMAL_FRACTIONAL;

    /// @notice EIP-712 type hash for gasless position-operator approvals.
    /// @dev    PORT-ONLY. The signed payload binds the owner, operator,
    ///         approval value, current per-owner nonce, and deadline. The
    ///         domain separator below additionally binds chain and contract.
    bytes32 public constant PERMIT_POSITION_OPERATOR_TYPEHASH = keccak256(
        "PermitPositionOperator(address owner,address operator,bool approved,uint256 nonce,uint256 deadline)"
    );

    bytes32 private constant _EIP712_DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 private constant _EIP712_NAME_HASH = keccak256("Membrane Cdp");
    bytes32 private constant _EIP712_VERSION_HASH = keccak256("1");

    // -----------------------------------------------------------------
    // Constants — Stream 4 (deployment vaults)
    //
    // REMEDIATION (Stream 4 / DV-1, DV-2, DV-3): venue-recall flow as
    // described in AUTONOMOUS_COLLATERAL.md §11. Locked design knobs:
    //   - MAX 3 venues per position
    //   - 1-day GLOBAL ban after a venue's first liquidation failure
    //   - Gas-metered view + external calls so malicious venues can
    //     halt at most one liquidation (and never re-burn gas within
    //     the ban window)
    // Rust ref: contracts/cdp/src/liquidations.rs:600-689.
    // -----------------------------------------------------------------

    /// @notice REMEDIATION (Stream 4 / DV-1) — per-position cap on
    ///         deployment venues. Bounds the linear scan inside
    ///         `_step1_5_venueRecall` and `_step1_5` registration paths
    ///         so the gas envelope of the cascade is deterministic.
    uint8 public constant MAX_DEPLOYMENT_VENUES_PER_POSITION = 3;

    /// @notice REMEDIATION (H2) — hard cap on the number of rate segments a
    ///         single position may hold (per `rate_segments` / `peg_rate_segments`
    ///         list). Since every debt-touching path — including the
    ///         permissionless `liquidate()` — is O(segments), a large enough
    ///         count pushes `liquidate()` past the block gas limit and makes
    ///         the position permanently unliquidatable (socialized bad debt).
    /// @dev    Q85 / R58: FLOATING debt is ONE segment per list whatever the
    ///         rate history (it accrues from `rateIndex`, so a new rate
    ///         regime never pushes a segment), and the cap is unreachable for
    ///         it. The cap now bounds FIXED-RATE segments only (one per
    ///         distinct fixed rate, pushed by the fixed-rate hook).
    uint256 public constant MAX_RATE_SEGMENTS_PER_POSITION = 64;

    /// @notice REMEDIATION (Stream 4 / DV-5) — gas budget for
    ///         `IDeployableVenue.retrievableCdt` (VIEW). A 150k allowance
    ///         catches venues that try to gas-grief the cascade in the
    ///         view-call lane.
    uint32 public constant VENUE_VIEW_GAS_LIMIT = 150_000;

    /// @notice REMEDIATION (Stream 4 / DV-5) — gas budget for
    ///         `IDeployableVenue.repayUserDebt` (MUTATING). The 1.2m
    ///         allowance covers the bounded worst-case CuratorVault recall
    ///         (ten deployment leaves plus exact pooled-share pricing).
    ///         Venues that exceed it are marked failed.
    uint32 public constant VENUE_CALL_GAS_LIMIT = 1_200_000;

    /// @notice REMEDIATION (Stream 4 / DV-5) — minimum gas left in the
    ///         outer call frame before invoking a venue. Ensures the
    ///         rest of the liquidation cascade (collateral seizure,
    ///         bad-debt routing) still has headroom even if a venue
    ///         eats its full allowance.
    uint32 public constant VENUE_LIQ_MIN_RESERVE_GAS = 300_000;

    /// @notice REMEDIATION (Stream 4 / DV-2) — duration of the GLOBAL
    ///         ban placed on a venue after its first failed liquidation
    ///         (revert on retrievableCdt, revert on repayUserDebt, or
    ///         silent zero-delta transfer). The owner-approved 12-hour window
    ///         pauses repeated failing calls while keeping a transient outage
    ///         from permanently blocking recall.
    uint32 public constant VENUE_BAN_DURATION = 12 hours;

    // -----------------------------------------------------------------
    // Types — cdp.qnt:84-156
    // -----------------------------------------------------------------

    /// @notice Mirrors `SupplyCap` cdp.qnt:84-89.
    /// @dev    `cap` is interpreted as MAX SHARE OF BASKET (DECIMAL_FRACTIONAL).
    ///         Rust `risk_engine.rs:154-207` enforces `current / basketTotal <=
    ///         supply_cap_ratio`. To preserve UX with the existing test surface
    ///         we additionally accept a `cap` value > 1e18 as an "absolute"
    ///         supply ceiling, expressed in CANONICAL 18-dec units regardless
    ///         of the asset's native decimals (see `_enforceSupplyCap`).
    ///         `current`/`debt_total` remain RAW native-unit accumulators.
    struct SupplyCap {
        bytes32 asset_denom;
        uint256 cap;
        uint256 current;
        uint256 debt_total;
    }

    /// @notice Affiliation record per cdp.qnt:944-960.
    struct AffiliateData {
        address affiliate;
        uint256 fee;
        bytes32 label;
        uint64 timeAffiliated;
    }

    // PROPOSAL D2 (gas): `struct LiquidationPropagation` (cdp.qnt:144-156) and
    // the `repayPropagation` state it backed are GONE. Per Translation Rule 4
    // the engine call is synchronous on EVM, so the snapshot was informational
    // only and nothing ever read it back. See the removal note at the old
    // declaration site below.

    /// @notice Freeze-timer pair — mirrors Rust `FREEZE_TIMER`
    ///         (`positions.rs:3372-3393`). On freeze, `startTime` stamps now;
    ///         on unfreeze, `endTime` stamps now. The 1-hour grace gate in
    ///         `liquidate` consults `endTime`.
    struct FreezeTimer {
        uint64 startTime;
        uint64 endTime;
    }

    // -----------------------------------------------------------------
    // Storage
    // -----------------------------------------------------------------

    // REMEDIATION (Stream 3.D revert — autonomous-freeze flag deletion).
    // The persistent `basketFrozenAutonomous` flag was an overreach: an
    // invariant breach should revert the current transaction; state should
    // never persist. The flag and its supporting paths
    // (`tryClearBasketFreeze`, `triggerAutonomousFreeze`,
    // `_tryAutonomousFreezeFromInvariantBreach`, the try/catch wrapper
    // around `_assertCollateralRateAlignment`) are deleted. The assertion
    // now reverts directly. The `notFrozen` modifier is preserved as a
    // no-op so the existing caller annotations stay valid; per-asset
    // bad-debt freezes (`bad_debt_freeze[asset]`) are a separate concept
    // and remain in force.

    /// @notice Freeze-timer state (parity C-4 + Min-3 remediation).
    FreezeTimer public freezeTimer;

    /// @notice Outstanding minted CDT against this basket (mirrors
    ///         cdp.qnt:96 `credit_minted`).
    /// @dev    T3 single-source-of-truth (owner ruling 2026-07-16): NO LONGER a
    ///         stored field — `Debt.basket.cdt_minted` is the sole writer. Read
    ///         via the `creditMinted()` view below, which nets out the genesis
    ///         baseline so it stays POSITION-ONLY (== the old field, == Rust
    ///         `total_all_debt()`). Same selector as the old public getter, so
    ///         external callers are unaffected. Eliminates the borrow-time
    ///         double-write and fixes the repay-decrement bug.

    /// @notice Pending bad-debt accumulator (cdp.qnt:98). Routed through
    ///         the 5-step waterfall on absorb.
    uint256 public pendingBadDebt;

    /// @notice Exact terminal bad debt recoverable from principal that remains
    ///         bound to a liquidated position's CuratorVault allocations.
    /// @dev    Position-scoped so one liquidation cannot duplicate the lien
    ///         across the position's bounded set of CuratorVaults. Recording
    ///         the due amount does not reduce global vault NAV or classify a
    ///         later principal recovery as carry yield.
    mapping(uint256 => uint256) public badDebtRecoveryDue;

    /// @notice Transient (per-`liquidate`) accumulator of CDT recalled from
    ///         deployment venues during the engine's Step-1.5 pass. The engine
    ///         adds each `applied` recall to its `debtRepaid` result AND calls
    ///         `applyVenueRecall`, which already drains segments + retires that
    ///         principal. So the partial-liquidation settlement must subtract
    ///         this from the reported `debtRepaid` before draining/retiring
    ///         again — otherwise the recalled principal is retired twice
    ///         (under-counts `cdt_minted`) and the segments over-drained.
    ///         Reset at the start of each `liquidate`; `nonReentrant` guards it
    ///         against cross-liquidation contamination.
    uint256 private _recalledDebtThisLiq;

    /// @dev Q89 merge (2026-11-15). The position the engine is liquidating
    ///      right now, for `recordPendingBadDebt`'s recovery-cap attribution
    ///      (curator line). Replaces the read of the `repayPropagation`
    ///      storage mirror that `master` removed for gas (PROPOSAL D2):
    ///      transient storage costs no SSTORE and cannot leak across calls.
    uint256 private transient _liqActivePositionId;
    bool private transient _liqActive;

    /// @notice Per-asset live total borrowed against `asset` — drives the
    ///         onboarding-window borrow cap (AUTONOMOUS_COLLATERAL.md §3).
    mapping(bytes32 => uint256) public totalBorrowedAgainstAsset;

    /// @notice Per-asset registered max-LTV — used by invariants and
    ///         basket-supply cap math.
    SupplyCap[] public supplyCaps;
    mapping(bytes32 => uint256) public supplyCapIndex; // 1-based; 0 = absent

    /// @notice Position counter per cdp.qnt `current_position_id`.
    uint256 public currentPositionId;

    /// @notice Per-user list of positions.
    mapping(address => uint256[]) public userPositionIds;

    /// @notice REMEDIATION (Stream 4 / DV-1) — allocator-maintained
    ///         per-position deployment venue pointer. Each entry is a contract
    ///         implementing `IDeployableVenue`. `deployedAmount` mirrors the
    ///         allocator's measured principal; recall still uses balance-delta
    ///         accounting and never trusts it for debt offsets.
    /// @dev    Rust ref: `DeploymentVenue` (positions.rs) +
    ///         `liquidations.rs:600-689`.
    struct DeploymentVenue {
        address venue;          // implements IDeployableVenue
        uint256 deployedAmount; // allocator-measured principal (informational for recall)
    }

    /// @notice Position storage by id. Position structs hold collateral and
    ///         rate-segment lists.
    struct StoredPosition {
        uint256 position_id;
        address owner;
        CdpInternal.CAsset[] collateral_assets;
        CdpInternal.RateSegment[] rate_segments;
        CdpInternal.RateSegment[] peg_rate_segments;
        uint256 pending_interest;
        uint256 total_interest_accrued;
        bool exists;
        // [Class A] every position tracks the asset it borrowed against
        // for the *latest* increaseDebt. Lets `closePosition` decrement
        // the right `totalBorrowedAgainstAsset` and supply-cap debt
        // (M-7). A position is borrowed against at most one asset at a
        // time in the simplified port.
        bytes32 borrowAsset;
        // [Class D] timestamp of the last per-position accrual. Used by
        // `_accruePosition` to derive elapsed in lieu of caller input.
        uint64 lastAccrued;
        // Q85 / R58 floating debt: `rateIndex` (∫ currentAdaptiveRate dt) at
        // the LAST accrual. Floating interest for a window is
        // principal × (rateIndex − this) / (1e18 × SECONDS_PER_YEAR). Written
        // on every accrual, including the no-debt branch, so new debt is
        // never charged for time before it existed. Packs with `lastAccrued`
        // (64 + 192 bits, one slot that every accrual already writes), so no
        // later field moves.
        uint192 rateIndexAtLastAccrual;
        // REMEDIATION (Stream 4 / DV-1): per-position list of external
        // contracts holding this owner's CDT. Bounded at
        // MAX_DEPLOYMENT_VENUES_PER_POSITION (=3) so the linear scan in
        // `_step1_5_venueRecall` is O(constant).
        DeploymentVenue[] deployedTo;
        // Carry-spine (CS-1): allocator-measured deployed principal observed
        // at the LAST accrual boundary. Accrual
        // charges the uncovered fraction using min(now, this snapshot) so a
        // deposit made mid-window can never retro-zero-rate the elapsed
        // undeployed time. PORT-ONLY (N4), docs/CARRY-SPINE-DESIGN.md §2.
        uint256 coveredAtLastAccrual;
        // R16 no-lag surcharge: the stress controller's cumulative index
        // (∫ s dt) at the LAST accrual, stored +1 so 0 means "never
        // snapshotted" (first touch initializes without back-charging).
        uint256 surchargeCumAtLastAccrual;
    }

    mapping(uint256 => StoredPosition) internal _positions;

    /// @notice Per-position affiliations.
    mapping(uint256 => AffiliateData[]) internal _affiliations;

    /// @notice R77 — the time a position's affiliates were last paid out of
    ///         an interest payment. The next payment pays each affiliate for
    ///         the part of `[this, now]` in which it was the newest one.
    mapping(uint256 => uint64) public affiliatePaidAt;

    // PROPOSAL D2 (gas): `LiquidationPropagation public repayPropagation`
    // removed. It was WRITE-ONLY: set at the top of `liquidate()` and cleared
    // at the end, five storage slots per liquidation, and no contract, lens,
    // script or off-chain caller ever read the auto-getter. The information it
    // mirrored (target owner, position id, caller) is already carried by the
    // synchronous `liquidationEngine.liquidate(positionId, positionOwner,
    // msg.sender)` argument list and by the `PositionLiquidated` event.
    // PORT DIVERGENCE pending the owner's ruling: `cdp.qnt:144-156` still
    // models `liquidation_propagation`.

    /// @notice Per-asset rate assurance snapshot — mirrors
    ///         `collateral_rate_assurance` storage in cdp.qnt:204.
    mapping(bytes32 => uint256) public collateralRateAssurance;

    /// @notice Affiliate-fee max (DECIMAL_FRACTIONAL). Set by config; must be
    ///         ≤ MAX_AFFILIATE_FEE.
    uint256 public affiliateFeeMax;

    // Q58 (owner 2026-11-09): `liqFee` / `cdp.liq_fee` DELETED — the protocol
    // takes no liquidation fee. The Quint `config.liq_fee` mirror is fed 0.

    /// @notice Liquidation-stat ring buffer length cap.
    uint256 public liquidationStatLimit;

    /// @notice Live count of recorded liquidation stats (ring-buffered).
    /// @dev    Parity M-9 — the counter rolls over instead of freezing.
    uint256 public liquidationStatsLength;

    /// @notice Min position debt (cdp.qnt:173).
    uint256 public debtMinimum;

    // -----------------------------------------------------------------
    // Cross-organ wiring (settable; default address(0) per port plan)
    // -----------------------------------------------------------------

    Collateral public collateral;
    Debt public debtContract;
    SystemDiscounts public systemDiscounts;
    IRevDistReserveAbsorber public revenueDistributor;
    ILtvDiscoQueueAuction public ltvDisco;
    ITransmuterJuniorAbsorber public transmuterJunior;
    ITransmuterSeniorAbsorber public transmuterSenior;
    ILiquidationEngine public liquidationEngine;
    address public auctionContract;

    /// @notice Price oracle. Required for solvency checks; address(0) means
    ///         every flow that needs a price MUST revert.
    /// @dev    Set via `setOracle` (owner-only). Per audit C-3, replaces
    ///         the prior caller-supplied price arrays. Typed against
    ///         `IOracleMin` so tests can supply a mock without standing
    ///         up the full Uniswap V3 stack.
    IOracleMin public oracle;

    /// @notice PointsSystem debt-action hook (volatility-window borrower
    ///         weight). address(0) = points not wired; every hook call is
    ///         skipped, nothing else changes. One-shot wired via
    ///         `setPointsSystem` — launch wiring only, immutable after.
    address public pointsSystem;

    /// @notice Per-denom ERC20 mapping for collateral pull/push.
    /// @dev    Tokenfactory denom-keyed transfers on CosmWasm map to
    ///         per-asset ERC20s on EVM. Owner registers each denom → ERC20
    ///         pair via `setAssetToken`. `deposit`, `withdraw`, `repay`,
    ///         and `closePosition` use this to move actual tokens.
    mapping(bytes32 => IERC20) public assetToken;

    /// @notice Reverse of {assetToken}, keyed by SEGMENT: `segmentKey(token,
    ///         ltvCap)` → the ONE denom listed for that (token, cap) pair
    ///         (`bytes32(0)` = none). Owner ruling 2026-09-19: a listing IS a
    ///         (token, cap) pair; an asset evolves by adding a segment at a
    ///         NEW cap (new denom), never by a second denom at the same cap.
    ///         Written only by `setAssetToken`, so for every wired denom `d`
    ///         with token `t`: `denomOfSegment[segmentOf(d)] == d` — the
    ///         injectivity guard behind `TokenAlreadyWired`. The cap is read
    ///         from `collateral` (see {_ltvCapOf}); until a Collateral that
    ///         reports caps is wired every denom shares the cap-0 segment,
    ///         i.e. plain one-denom-per-token.
    mapping(bytes32 => bytes32) public denomOfSegment;

    /// @notice The FIRST denom ever wired for a token (`bytes32(0)` = none).
    ///         The autonomous self-wire (BA-7, caller == `ltvDisco`) may only
    ///         list a token that has NO segment yet: adding a segment to a
    ///         listed token is an OWNER act (or, once built, a Disco cap VOTE
    ///         — that lane relaxes this check when it lands). Without it every
    ///         launch asset listed above the default cap would get a free,
    ///         permissionless default-cap segment with no cap row and no
    ///         custody flag (refuter F1, 2026-09-19).
    mapping(address => bytes32) public firstDenomOfToken;

    /// @notice Native ERC20 decimals per denom, captured in `setAssetToken`
    ///         (default 18 when the token doesn't answer `decimals()`).
    ///         `0` = never captured ⇒ treated as 18 (identity normalization),
    ///         so denoms without a wired ERC20 keep pre-existing behavior.
    ///         Consumed only by supply-cap accounting: `_enforceSupplyCap`
    ///         compares/aggregates in CANONICAL 18-dec units so absolute caps
    ///         are expressible for 6-dec tokens and the ratio basket total is
    ///         not distorted by mixed-decimal raw sums.
    mapping(bytes32 => uint8) public assetDecimals;

    // -----------------------------------------------------------------
    // Collateral custody isolation (net-new; PORT NOTE: no Quint parity)
    // -----------------------------------------------------------------
    // A "custodied" denom is held per-position in its own EIP-1167
    // minimal-proxy clone instead of the shared CDP pool, so an issuer freeze
    // (e.g. Circle blacklisting an address) freezes only that one position's
    // funds.
    //
    // DEFAULT-ON, WITH NO LEVER AT ALL (owner ruling 2026-09-18). Custody is
    // not an opt-in registry and not an opt-out either: every denom with a
    // wired `assetToken` is custodied, full stop. Owner's words: "we cannot
    // trust depositors or curators to flag an asset as blacklistable, and they
    // may not even know — so detection stays abstract and we custody
    // everything." The follow-on ruling the same day removed the exemption
    // escape hatch as well ("there is no need for exemptions"), so custody
    // carries ZERO configuration surface: nothing about custody has to be done
    // before `renounceOwnership`, and nothing about it can be changed after.
    //
    // The defect this closes: the old `isCustodiedDenom` mapping had exactly
    // ONE writer (`setCustodiedDenom`, `onlyOwner`, no timelock field), so an
    // asset onboarded autonomously after `renounceOwnership` could NEVER be
    // custodied — "all collateral custodied" held only for whatever the owner
    // flagged inside the launch window, and was false forever after.
    //
    // MONOTONICITY (why the removal is a safety property, not just less code):
    // `isCustodiedDenom` is now exactly `assetToken[denom] != address(0)`, and
    // `setAssetToken` is create-once (`AssetTokenAlreadyWired`), so the
    // predicate can only ever go false → true. The withdraw/close payout
    // routing reads it BEFORE it reconciles custody, so a true → false flip
    // would have paid a withdrawer out of the shared pool while the funds sat
    // in the clone. With no writer able to produce that flip, that hazard is
    // unreachable by construction. See `specs/FROZEN_COLLATERAL.md` and
    // `specs/CAPITAL_LOSS_SURFACE.md` rows CU-1 / CU-6.
    //
    // SHAPE: ONE clone per POSITION, holding EVERY custodied denom that
    // position owns — NOT one clone per (position, denom). The censorship
    // rationale is that any asset may carry an issuer freeze and you cannot
    // know which ex ante, so each user's collateral must sit at an address no
    // other user shares; one clone per position already achieves that.

    /// @notice EIP-1167 implementation every per-position custody clone
    ///         delegates to (a `PositionCustody`). Owner-set via
    ///         `setUsdcCustodyImpl`.
    /// @dev    LEGACY NAME: kept `usdcCustodyImpl` because it is part of the
    ///         already-published governance ABI. It is denom-agnostic now.
    address public usdcCustodyImpl;

    // DELETED 2026-09-18 (owner ruling, same day as the inversion):
    //   mapping(bytes32 => bool) public isCustodyExempt;
    //     The opt-OUT that briefly replaced the old opt-IN registry. The owner
    //     ruled there is no need for exemptions, so the axis is gone entirely
    //     and {isCustodiedDenom} is a single conjunct. Removing it also makes
    //     the predicate MONOTONIC — see the header note above.

    /// @notice positionId ⇒ its custody clone (address(0) = none yet). ONE
    ///         address per position; the clone holds many tokens.
    mapping(uint256 => address) public custodyOf;

    /// @notice (positionId, denom) ⇒ the seizure path OBSERVED an issuer
    ///         freeze: the ERC20 transfer itself failed inside an engine-gated
    ///         liquidation, with the {SeizureTransfer} guard stack ruling out
    ///         gas games and recipient-specific failures. Complements the live
    ///         {AssetFreezeList} probe for issuers whose freeze-list ABI is
    ///         unknown.
    /// @dev    SECURITY INVARIANT — WRITE SITES: set ONLY inside
    ///         `pullFee`/`sellCollateralViaWall` (both `onlyEngine`, reachable
    ///         only from a real liquidation of an insolvent position), and
    ///         cleared ONLY when a real outbound transfer of the denom
    ///         SUCCEEDS for that position (withdraw path) — clearing narrows
    ///         auctionability, so it needs no stronger gate. This flag gates
    ///         the PERMISSIONLESS blacklist auction; never add a write path a
    ///         permissionless caller can reach.
    mapping(uint256 => mapping(bytes32 => bool)) public observedFrozen;

    /// @notice Recipient of an UNSOLD frozen-USDC clone once a position is
    ///         routed to the bad-debt cycle. Owner-set; falls back to `owner`.
    address public protocolTreasury;

    /// @notice Pluggable sell-wall backend (liquidation step 5). Owner-set;
    ///         address(0) ⇒ sell wall skipped (leftover debt → bad-debt cascade).
    address public sellWallRouter;

    /// @notice Rate-engine config snapshot. Owner-set via timelock.
    /// @dev    Defaults: base = 1%/yr, max = 100%/yr, min = 0%/yr. The
    ///         acquisition bump was retired (W1 Stage 3 — HP-22).
    CdpInternal.RatesConfig public ratesConfig;

    /// @notice The smoothed FLOATING borrow rate (DECIMAL_FRACTIONAL per
    ///         year). Every floating position pays this rate from the last
    ///         refresh until the next one. Rust
    ///         `Rates.current_adaptive_rate[i]` (rates.rs:386-389).
    /// @dev    Refreshed by `_refreshAdaptiveRate` at the start of EVERY
    ///         accrual (and by the permissionless `accrue`). DESTINATION
    ///         SWAP (W1 Stage 3, 2026-07-21 — HP-35 / HP-35b): the destination
    ///         is the AVOIDANCE RATE read from the wired
    ///         `IAvoidanceRateSource` (or `ratesConfig.baseInterestRate`
    ///         when unwired), clamped to [min, max] then exponentially
    ///         smoothed.
    ///
    ///         Q85 / R58 (owner 2026-11-13): ONE rate for every collateral
    ///         asset. It was a per-asset map, but every asset read the same
    ///         destination, so the entries differed only by when each asset
    ///         was last refreshed (Rust keeps one clock for all assets,
    ///         rates.rs:366, :451). Decision D1 in
    ///         docs/Q85-FLOATING-DEBT-DESIGN.md.
    uint256 public currentAdaptiveRate;

    /// @notice Fallback credit-price snapshot for the CPC (credit-price-rate
    ///         controller). DECIMAL_FRACTIONAL units; 1e18 = peg.
    /// @dev    REMEDIATION (CDP-rates-cpc-oracle): the CPC now reads the
    ///         CDT price from the wired Oracle via `_creditPriceForController`,
    ///         keyed by `cdtDenom`. This field is the SAFETY FALLBACK used
    ///         when the oracle is unset, reverts, or reports the price as
    ///         unsafe — governance can still push a manual reading.
    ///         When neither path produces a usable price the controller
    ///         silently no-ops (rate passes through unchanged).
    uint256 public creditPriceSnapshot;

    // REMEDIATION (Phase O Stream 3.D): `cpcTargetCreditPrice` is now the
    // compile-time constant `CPC_TARGET_CREDIT_PRICE = DECIMAL_FRACTIONAL`.
    // The previous storage slot and `setCpcTargetCreditPrice` setter are
    // deleted; see the prior NatSpec preserved on the constant at the
    // top of this contract.

    /// @notice Oracle key under which the CDT price is registered.
    /// @dev    REMEDIATION (CDP-rates-cpc-oracle): the CPC reads
    ///         `oracle.getPrice(cdtDenom)` to obtain the live CDT price.
    ///         When zero, the oracle path is disabled and the controller
    ///         falls back to `creditPriceSnapshot`.
    bytes32 public cdtDenom;

    /// @notice Which tier of the credit-price ladder the controller is
    ///         actually resolving to right now.
    /// @dev    REMEDIATION (D7, 2026-08-15). `_creditPriceForController`
    ///         degrades silently through three tiers, so a system whose CDT
    ///         feed was never wired returns the peg constant and is
    ///         INDISTINGUISHABLE — on-chain and to every off-chain probe —
    ///         from a system whose live feed happens to read exactly 1.0.
    ///         That is the D4 defect class (an unknown state rendering as a
    ///         confident known one). The ladder itself is deliberately
    ///         non-reverting (a broken oracle must not DoS borrow-rate
    ///         refresh), so the remedy is an EXPLICIT SIGNAL rather than a
    ///         revert: `creditPriceSource()` says which tier produced the
    ///         number, and `DeployFullSystem._assertConformance` rejects a
    ///         deploy that leaves it `Unconfigured`.
    enum CreditPriceSource {
        /// @dev `cdtDenom` and/or `oracle` unset — the CDT feed was never
        ///      wired. The returned price is NOT a market observation.
        Unconfigured,
        /// @dev Live, price-safe, non-zero oracle reading. The only tier
        ///      that represents an actual market price.
        Oracle,
        /// @dev Feed IS configured but currently unusable (circuit-breaker
        ///      tripped, reverting, or zero) — served from
        ///      `creditPriceSnapshot`, or from the peg when that is zero too.
        OracleDegraded
    }

    /// @notice Wired Transmuter contract for the peg-debt swap (CDT→USDC).
    /// @dev    Set via `setTransmuterForPeg(address)` (owner-only). When
    ///         `address(0)`, `increaseDebt(...,pegDebt=true,...)` reverts
    ///         with `TransmuterNotWired`. Mirrors Rust
    ///         `positions.rs:1438-1442` (`config.transmuter_addr.is_none()`
    ///         check on the peg path).
    ITransmuterPegSwap public transmuterForPeg;

    /// @notice Last-refresh timestamp of the floating rate: the ONE rate
    ///         clock (Rust `rates.rates_last_accrued`, rates.rs:366, :451).
    /// @dev    REMEDIATION (CDP-rates-smoothing): the exponential-smoothing
    ///         port (`CdpInternal.adaptiveSmoothRate`) needs `time_elapsed`
    ///         between refreshes. We stamp this on every `_refreshAdaptiveRate`
    ///         call. Bootstrap: zero means "never refreshed"; the smoothing
    ///         routine jumps straight to the destination rate
    ///         (rates.rs:71-75).
    uint64 public rateLastAccruedAt;

    /// @notice Q85 / R58 — the cumulative floating-rate index:
    ///         ∫ currentAdaptiveRate dt, in (annual-rate WAD × seconds), the
    ///         unit of the R16 stress index. Monotone non-decreasing.
    /// @dev    `_refreshAdaptiveRate` adds `OLD rate × elapsed` BEFORE it
    ///         moves the rate, so a refresh can change what borrowers pay
    ///         from now on and can never re-price time that already passed.
    ///         No division: the index carries no rounding. Packed with
    ///         `rateLastAccruedAt` (one SSTORE per refresh). uint192 holds
    ///         the index of a 200 %/yr rate for 1e32 years, so the narrowing
    ///         casts in `_refreshAdaptiveRate` / `_accruePositionAt` cannot
    ///         truncate at any rate `maxAdaptiveRate` can carry.
    uint192 public rateIndex;

    /// @notice Wired source of the adaptive-rate DESTINATION (the avoidance
    ///         rate). SET-ONCE: once wired it can never be re-pointed (see
    ///         `setAvoidanceRateSource`).
    /// @dev    PORT-ONLY seam (W1 Stage 3, 2026-07-21). When `address(0)`
    ///         (the pre-W3 state) the destination falls back to
    ///         `ratesConfig.baseInterestRate`. Once a source is wired, a
    ///         reverting `avoidanceRate()` HARD-REVERTS the rate refresh
    ///         (no silent fallback) so a wired-but-broken source is visible,
    ///         consistent with the repo's revert-vs-no-op policy for
    ///         safety-critical reads. Future implementation is the LQ
    ///         lowest-bucket AUM-weighted rate (HP-35b).
    address public avoidanceRateSource;

    /// @notice Q58-B (owner 2026-11-09): latch, set by the first
    ///         adaptive-rate refresh after the wired source reports a
    ///         DISCOVERED rate (`avoidanceRateDiscovered()`). That refresh
    ///         jumps straight to the discovered rate instead of smoothing up
    ///         from the genesis seed or the config fallback (board Q53: at
    ///         k = 1/yr the seed stayed > 100 bp low for 149 days). Later
    ///         refreshes smooth as before. One latch for the one floating
    ///         rate (Q85 D1).
    bool public adaptiveRateAnchored;

    /// @notice R16 — SET-ONCE LiquidityStressController whose cumulative
    ///         surcharge index is charged on UNCOVERED principal at every
    ///         accrual (no segment-rate lag). `address(0)` = no surcharge.
    address public stressController;

    /// @notice Q85 — SET-ONCE fixed-rate (floor-loan) module. The only
    ///         caller of `increaseDebtFixed` and `convertFixedToVariable`,
    ///         and the address that receives the fixed-over-floating interest
    ///         excess. `address(0)` (the deploy default): both mutators
    ///         revert and no excess is ever paid.
    /// @dev    PORT-ONLY (no Rust analogue; the Rust protocol-priced 1/3/6-month
    ///         feature stays removed, 2026-08-17). Owner rulings 2026-11-12
    ///         (register G12, G13) and 2026-11-13. The module itself is not
    ///         built; this is the Cdp-side hook only.
    ///         docs/Q85-FLOATING-DEBT-DESIGN.md §5; capital-loss row Q85.FD-2.
    address public override fixedRateModule;

    /// @notice Q85 — per-position fixed-versus-floating ledger. Cumulative,
    ///         never decreasing, written only by `_accruePositionAt` and
    ///         `_takeFixedRateExcess`.
    ///           fixedAccrued    interest the BORROWER accrued on fixed-rate
    ///                           principal (it is inside `pending_interest`
    ///                           and `total_interest_accrued`)
    ///           floatingAccrued interest the SAME principal accrued against
    ///                           the floating index — what lenders would have
    ///                           earned at the floating rate
    ///           excessPaid      CDT already sent to `fixedRateModule`
    ///         Both accrual legs carry the same coverage share and discount.
    struct FixedRateGap {
        uint128 fixedAccrued;
        uint128 floatingAccrued;
        uint128 excessPaid;
    }

    mapping(uint256 => FixedRateGap) internal _fixedRateGap;

    /// @notice HP-41 — SET-ONCE authorized writer of deposit-voted supply
    ///         caps (the `DiscoCapVoting` contract). While unwired
    ///         (`address(0)`) the voted-cap seam reverts; caps are then only
    ///         settable by the owner via `registerSupplyCap`. PORT-ONLY (N4):
    ///         docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md §A7 HP-41.
    address public supplyCapVoter;

    /// @notice Carry-spine (CS-1) — per-owner-per-venue single-position
    ///         coverage claim. A venue's coverage counts ONLY toward the
    ///         position stamped here. The allocator binds the first position
    ///         and releases the stamp only when measured principal reaches
    ///         zero, killing multi-position double-cover. 0 ⇒ unclaimed.
    mapping(address => mapping(address => uint256)) public venueCoverageClaimedBy;

    /// @notice REMEDIATION (Stream 4 / DV-2) — global venue ban registry.
    ///         A venue is banned protocol-wide (not per-position) when it
    ///         fails a liquidation recall: reverts in either
    ///         `retrievableCdt` or `repayUserDebt`, or accepts the call
    ///         but transfers zero CDT. WHY GLOBAL: a venue that misbehaves
    ///         for one user is overwhelmingly likely to misbehave for all
    ///         — buggy code, drained reserves, or actively malicious. The
    ///         ban runs for `VENUE_BAN_DURATION` (12 hours) from the failure
    ///         timestamp; subsequent liquidations skip the venue without
    ///         burning gas. Allocator binding also rejects banned venues.
    ///         After the ban expires recall and new allocation binding resume.
    ///         Storage is `uint64`; `block.timestamp + 12 hours` fits easily.
    mapping(address => uint64) public globalVenueBannedUntil;

    /// @notice Per-position operator approvals. `positionOperator[owner][op]`
    ///         is true when `owner` has authorized `op` to act on the owner's
    ///         positions (borrow / withdraw) on their behalf. Opt-in, blanket,
    ///         per-owner consent — mirrors ERC-721 `setApprovalForAll`. Used by
    ///         the periphery `CdpRouter` to execute atomic multi-step flows.
    /// @dev    PORT-ONLY periphery-enablement (position operators) — no Rust
    ///         counterpart; excluded from parity audits. Owner-approved
    ///         2026-07-06.  STORAGE-SAFETY: appended after all pre-existing
    ///         state variables; no existing slot order changed.
    mapping(address => mapping(address => bool)) public positionOperator;

    /// @notice Next nonce accepted by `permitPositionOperator` for each owner.
    /// @dev    Separate nonce lanes prevent one owner's permits from affecting
    ///         any other owner's signed approvals.
    mapping(address => uint256) public positionOperatorNonces;

    /// @notice SET-ONCE CuratorAllocator organ. Its measured principal ledger
    ///         is the sole authority for deployed-debt carry coverage.
    address public curatorAllocator;

    // -----------------------------------------------------------------
    // Errors
    // -----------------------------------------------------------------

    // REMEDIATION (Stream 3.D revert): `BasketFrozen()` removed — the
    // persistent autonomous-freeze flag is gone, so the only paths that
    // emitted this revert have been deleted.
    error NotAuction();
    error NotEngine();
    // USDC blacklist isolation (net-new)
    error CustodyImplUnset();
    // DELETED 2026-09-18 with the default-on inversion:
    //   error CustodyConfigInvalid(bytes32 denom);
    //     Its precondition ("no custodied denom without a wired ERC20") is now
    //     the WHOLE of {isCustodiedDenom} (the exemption conjunct was deleted
    //     the same day), so the state it rejected is unreachable and nothing
    //     can emit it. Had no other call site.
    error NoUsdcCustody(uint256 positionId);
    /// @notice {probeFrozen} was asked about a denom the position does not hold.
    ///         The lever only ever speaks about real collateral of a real
    ///         position — never an arbitrary (position, denom) pair.
    error DenomNotPositionCollateral(uint256 positionId, bytes32 denom);
    /// @notice {probeFrozen} found no address holding the denom for this
    ///         position (custodied denom, but the position owns no clone).
    /// @dev    RESTORED 2026-09-19 (owner ruling). A short-lived working-tree
    ///         change deleted this error and made {probeFrozen} fall back to
    ///         probing the SHARED POOL for a custodied denom whose position has
    ///         no clone. That pooled fallback is forbidden: a single issuer
    ///         action against the CDP's own address would have flipped EVERY
    ///         sub-floor position to frozen — and therefore auctionable — at
    ///         once. See {_isFrozenFor} for the full reasoning; the short form
    ///         is that `CUSTODY_VALUE_FLOOR` ($5) sits deliberately BELOW
    ///         `DEBT_MINIMUM` (library default 100e18; the shipped deploy wires 20e18 -- either way far above the $5 floor), so every position carrying debt is
    ///         always ABOVE THE FLOOR and only never-borrowed dust is ever
    ///         pooled by the floor. (NOT "always isolated" — a blacklist-
    ///         auction settlement leaves a debt-carrying position pointer-less
    ///         until its next touch. Benign, because a pointer-less position
    ///         reads healthy rather than pooled; see {_isFrozenFor}.)
    error NoProbeHolder(uint256 positionId, bytes32 denom);
    error PositionNotFrozen(uint256 positionId);
    error FrozenRoutingRequiresAllFrozen(uint256 positionId);
    error SellWallSlippage(uint256 received, uint256 minOut);
    error PositionNotFound(uint256 positionId);
    error TooManyPositions();
    error TooManyCollateralAssets(uint256 limit);
    error EmptyFunds();
    error AssetNotInBasket(bytes32 denom);
    error NotPositionOwner();
    error InsolventAfterAction();
    error DebtBelowMinimum(uint256 debt);
    error DebtCapExceeded();
    error AmountAboveDebt(uint256 amount, uint256 debt);
    error CollateralRateAssuranceFailed(bytes32 asset, uint256 expected, uint256 actual);
    error AffiliateFeeAboveCap(uint256 attempted, uint256 cap);
    error AffiliateLimitReached();
    error AffiliateFeeAboveMax(uint256 attempted, uint256 cap);
    error UnknownConfigField(bytes32 fieldId);
    error ZeroAmount();
    /// @notice `forwardInterestRevenue` is a self-call helper, not public API.
    error NotSelf();
    /// @notice Interest was collected but the position has neither collateral
    ///         nor a `borrowAsset` to attribute it to. Caught upstream, where
    ///         the interest is burned as a last resort.
    error NoAttributionKey();
    error UnregisteredCollateral(bytes32 denom);
    // ZeroAddress() inherited from MembraneAccessControl.
    error OracleNotSet();
    error MissingContractCode(address target);
    error AssetTokenNotSet(bytes32 denom);
    error PriceUnsafe(bytes32 asset);
    error LiquidationGraceActive(uint256 nowTs, uint256 graceEnds);
    error SupplyCapExceeded(bytes32 asset, uint256 current, uint256 cap);
    error WrongBorrowAsset(bytes32 expected, bytes32 supplied);
    /// @notice R73 — a borrow named an asset the position holds none of.
    error BorrowAssetNotHeld(uint256 positionId, bytes32 borrowAsset);
    error DuplicateAsset(bytes32 asset);
    /// @notice REMEDIATION (Phase O Stream 4 / Invariant B): a state-mutating
    ///         operation left a position under-collateralized when measured
    ///         from scratch against live oracle prices and current max-LTVs.
    error PositionUnsolventPostOp(uint256 positionId, uint256 debtUsd, uint256 backedUsd);
    /// @notice `liquidate` left the position at a HIGHER LTV than it found it.
    error LiquidationRaisedLtv(uint256 positionId);

    /// @notice Peg-debt port — peg-debt path attempted with no Transmuter
    ///         wired. Mirrors Rust `positions.rs:1438-1442`.
    error TransmuterNotWired();
    error InvalidCarrySplit(uint256 retainedCdt, uint256 convertedCdt, uint256 borrowed);

    /// @notice REMEDIATION (Stream 4 / DV-1): position already holds the
    ///         maximum number of deployment-venue pointers
    ///         (`MAX_DEPLOYMENT_VENUES_PER_POSITION = 3`).
    error TooManyDeploymentVenues(uint8 limit);
    error TooManyRateSegments(uint256 count, uint256 limit);
    /// @notice The allocator reports zero deployed principal for this user and
    ///         venue, so no recall pointer may be bound.
    error VenueHasNoFunds(address venue);
    /// @notice `setAvoidanceRateSource` called after the source was wired.
    error AvoidanceRateSourceAlreadyWired();
    /// @notice `setFixedRateModule` called after the module was wired.
    error FixedRateModuleAlreadyWired();
    /// @notice The fixed-rate hook is callable by `fixedRateModule` only
    ///         (fails closed while the module is unwired).
    error NotFixedRateModule();
    /// @notice A fixed borrower rate must be in (0, MAX_INTEREST_RATE_BPS].
    ///         Zero is the floating sentinel.
    error FixedRateOutOfBounds(uint256 fixedRate);
    /// @notice Q85: a borrow needs a readable avoidance-rate source. A wired
    ///         source that reverts or returns malformed data stops the DRAW
    ///         (never a repay, a close or a liquidation — those hold the rate).
    error AvoidanceRateSourceUnavailable();
    error StressControllerAlreadyWired();
    error StressControllerNotContract();
    error CuratorAllocatorAlreadyWired();
    error CuratorAllocatorNotWired();
    error NotCuratorAllocator(address caller);
    error PositionBindingClaimed(address user, address venue, uint256 positionId);
    error InvalidCuratorAllocatorWiring(address allocator, address configuredCdp);
    /// @notice `setSupplyCapVoter` called after the voter was wired (HP-41).
    error SupplyCapVoterAlreadyWired();
    /// @notice `setAssetToken` called for a denom whose ERC20 is already wired
    ///         (create-once — the autonomous self-wire keys on the token-address
    ///         trust anchor, so first-wire-wins is safe). AAW-R3.
    error AssetTokenAlreadyWired(bytes32 denom);
    /// @notice `setAssetToken` called with an ERC20 already wired under
    ///         `existingDenom` at the SAME LTV cap. denom→(token, cap) is
    ///         INJECTIVE: one segment, one denom — otherwise a duplicate
    ///         listing (e.g. the autonomous address-cast alias of an
    ///         owner-labelled token at the same cap) splits the supply cap,
    ///         custody isolation and delay window across two keys the caller
    ///         picks between per action.
    error TokenAlreadyWired(address token, bytes32 existingDenom);
    /// @notice The autonomous self-wire tried to add a segment to a token
    ///         that already has one (`existingDenom`). See {firstDenomOfToken}.
    error AutonomousSegmentNotAllowed(address token, bytes32 existingDenom);
    /// @notice `setVotedSupplyCap` called by a non-`supplyCapVoter` (HP-41).
    error NotSupplyCapVoter(address caller);
    /// @notice A cap write exceeded the overflow-sanity bound (HP-41 (c)). Not
    ///         an economic ceiling — reaching this means a bug or a compromised
    ///         cap writer, never a legitimate risk decision.
    error SupplyCapAboveSanityBound(uint256 cap, uint256 bound);
    /// @notice REMEDIATION (Stream 4 / DV-2): venue is currently under
    ///         the post-failure global ban. Try again after `untilTimestamp`.
    error VenueGloballyBanned(address venue, uint64 untilTimestamp);
    /// @notice A venue recall may retire debt only when the same transaction
    ///         can burn the corresponding CDT. Reverting keeps the venue,
    ///         token transfer, debt ledgers and borrower shares atomic.
    error RecallBurnUnavailable();
    error RecallTokenShortfall(uint256 required, uint256 available);
    /// @notice A position-operator permit was submitted after its deadline.
    error PositionOperatorPermitExpired(uint256 deadline);
    /// @notice The permit did not recover to the claimed position owner.
    error PositionOperatorInvalidSigner(address signer, address owner);

    // -----------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------

    event Deposit(address indexed owner, uint256 indexed positionId, bytes32 asset, uint256 amount);
    event Withdraw(address indexed owner, uint256 indexed positionId, bytes32 asset, uint256 amount);
    event DebtIncreased(address indexed owner, uint256 indexed positionId, bytes32 asset, uint256 amount);
    event InitialCarryAllocated(
        address indexed owner,
        uint256 indexed positionId,
        address indexed vault,
        uint256 borrowedCdt,
        uint256 convertedCdt,
        uint256 retainedCdt,
        uint256 pairedAssets,
        uint256 shares
    );
    event Repaid(address indexed owner, uint256 indexed positionId, uint256 amount);
    /// @notice The revenue sink rejected a repayment's interest slice; it was
    ///         burned instead so the repayment could still succeed. Monitor
    ///         this — a steady stream means revenue is being destroyed.
    event InterestRevenueForwardFailed(uint256 indexed positionId, uint256 amount);
    event PositionLiquidated(address indexed owner, uint256 indexed positionId);
    event PositionClosed(address indexed owner, uint256 indexed positionId);
    event InterestAccrued(uint256 indexed positionId, uint256 elapsed, uint256 grossInterest, uint256 discountedInterest);
    event BadDebtAbsorbed(
        bytes32 indexed asset,
        uint256 amountIn,
        uint256 reserveAbsorbed,
        uint256 discoRevAbsorbed,
        uint256 discoReserved,
        uint256 juniorRevAbsorbed,
        uint256 juniorAbsorbed,
        uint256 seniorRevAbsorbed,
        uint256 seniorAbsorbed,
        uint256 haircut
    );
    event AuctionShortfallHandled(
        bytes32 indexed asset,
        uint256 shortfall,
        uint256 juniorRevAbsorbed,
        uint256 juniorAbsorbed,
        uint256 seniorRevAbsorbed,
        uint256 seniorAbsorbed,
        uint256 haircut
    );
    event CollateralRateAlignmentChecked(bytes32 asset);
    event AffiliateAdded(uint256 indexed positionId, address indexed affiliate, uint256 fee);
    event OracleUpdated(address indexed previous, address indexed current);
    event PointsSystemWired(address indexed pointsSystem);
    event PointsHookFailed(uint256 indexed positionId);
    event AffiliateFeePaid(uint256 indexed positionId, address indexed affiliate, uint256 amount);
    event AssetTokenUpdated(bytes32 indexed denom, address indexed previous, address indexed current);
    event RatesConfigUpdated(uint256 baseRate, uint256 maxRate, uint256 minRate);
    event AvoidanceRateSourceSet(address indexed source);
    /// @notice Q58-B launch anchor: the floating rate jumped once to the
    ///         first DISCOVERED avoidance rate.
    event AdaptiveRateAnchored(uint256 rate);
    event FixedRateModuleSet(address indexed module);
    event FixedRateDebtIncreased(uint256 indexed positionId, uint256 amount, uint256 fixedRate);
    /// @notice Every fixed-rate segment of the position was folded into its
    ///         floating segment (`amount` of principal now floats).
    event FixedRateConverted(uint256 indexed positionId, uint256 amount);
    /// @notice `amount` of a cash interest payment on the position was the
    ///         fixed-over-floating excess and went to `fixedRateModule`.
    event FixedRateExcessPaid(uint256 indexed positionId, uint256 amount);
    /// @notice Q85: a wired avoidance-rate source could not be read on a
    ///         non-borrow accrual. The floating rate is HELD (`heldRate`) and
    ///         the index keeps advancing at it; a borrow reverts instead.
    event AdaptiveRateHeld(uint256 heldRate);
    event StressControllerSet(address indexed controller);
    event StressSurchargeAccrued(uint256 indexed positionId, uint256 uncoveredPrincipal, uint256 surcharge);
    event SupplyCapVoterSet(address indexed voter);
    event VotedSupplyCapApplied(bytes32 indexed denom, uint256 cap);

    /// @notice Emitted when an owner grants or revokes a position operator.
    /// @dev    PORT-ONLY periphery-enablement (position operators) — no Rust
    ///         counterpart; excluded from parity audits. Owner-approved 2026-07-06.
    event PositionOperatorSet(address indexed owner, address indexed operator, bool approved);
    event CuratorAllocatorSet(address indexed allocator);

    // USDC blacklist isolation (net-new)
    event UsdcCustodyImplUpdated(address indexed previous, address indexed current);
    // DELETED 2026-09-18: `CustodiedDenomUpdated(bytes32,bool)` and its
    // short-lived successor `CustodyExemptUpdated(bytes32,bool)`. Custody has
    // no config axis any more, so there is nothing to emit — it is derived
    // from the `setAssetToken` wire, whose own event is the audit trail.
    event ProtocolTreasuryUpdated(address indexed previous, address indexed current);
    event SellWallRouterUpdated(address indexed previous, address indexed current);
    event SellWallExecuted(uint256 indexed positionId, uint256 cdtRepaid);
    event UsdcCustodyDeployed(uint256 indexed positionId, address indexed clone);
    event FrozenCollateralSkipped(uint256 indexed positionId, bytes32 denom, uint256 amount);
    event CollateralFreezeCleared(uint256 indexed positionId, bytes32 denom);
    event FrozenCollateralExtracted(
        uint256 indexed positionId, address indexed winner, address indexed clone, uint256 faceAmount, uint256 repaid
    );
    event FrozenRoutedToBadDebt(
        uint256 indexed positionId, address indexed clone, address indexed protocol, uint256 faceAmount, uint256 badDebt
    );

    /// @notice REMEDIATION (Stream 4 / DV-1).
    event DeploymentVenueRegistered(uint256 indexed positionId, address indexed venue, uint256 deployedAmount);
    /// @notice Carry-spine per-accrual coverage telemetry.
    event CoverageApplied(uint256 indexed positionId, uint256 coverage, uint256 principalDebt);
    /// @notice REMEDIATION (Stream 4 / DV-1).
    event DeploymentVenueDeregistered(uint256 indexed positionId, address indexed venue);
    /// @notice REMEDIATION (Stream 4 / DV-2). Emitted by the engine-only
    ///         `markVenueLiquidationFailed` path.
    event VenueLiquidationFailed(uint256 indexed positionId, address indexed venue, uint64 bannedUntil);
    /// @notice REMEDIATION (Stream 4 / DV-3). Emitted by the engine-only
    ///         `applyVenueRecall` path AFTER the balance-delta debt offset.
    event VenueRecallSucceeded(uint256 indexed positionId, address indexed venue, uint256 amountRecalled);
    /// @notice Emitted for each exact bad-debt sink chunk attributed to a
    ///         liquidated position that still owns deployed CuratorVault
    ///         principal. Multi-denom chunks accumulate into one position cap.
    event BadDebtRecoveryDueRecorded(
        uint256 indexed positionId, bytes32 indexed asset, uint256 amount, uint256 cumulativeDue
    );
    // REMEDIATION (Stream 3.D revert): `BasketFrozenChanged` removed — the
    // emitting paths (`_recordFreeze` / `_recordUnfreeze`) are deleted.

    // -----------------------------------------------------------------
    // Modifiers
    // -----------------------------------------------------------------

    /// @dev REMEDIATION (Stream 3.D revert): the autonomous-freeze flag was
    ///      an overreach. Invariant breaches now revert the current tx via
    ///      `_assertCollateralRateAlignment` directly; no state persists.
    ///      The modifier is kept as a no-op so the existing annotations on
    ///      `deposit / withdraw / increaseDebt / repay / accrue / …` remain
    ///      valid call-site documentation of which paths are gated by the
    ///      rate-assurance invariant (now via direct assertion rather than
    ///      a persistent flag).
    modifier notFrozen() {
        _;
    }

    modifier onlyAuction() {
        if (msg.sender != auctionContract) revert NotAuction();
        _;
    }

    /// @notice Authorization for `recordPendingBadDebt`. Parity M-3 hardens
    ///         the prior `address(this)` self-call leak by collapsing the
    ///         authority to the LiquidationEngine only.
    modifier onlyEngine() {
        if (msg.sender != address(liquidationEngine)) revert NotEngine();
        _;
    }

    // -----------------------------------------------------------------
    // Constructor
    // -----------------------------------------------------------------

    struct ConstructorParams {
        address owner;
        address governance;
        address collateral;
        address debtContract;
        address systemDiscounts;
        address oracle;
        uint256 affiliateFeeMax;
        uint256 debtMinimum;
        uint256 liquidationStatLimit;
        uint256 baseInterestRate;
        uint256 maxAdaptiveRate;
    }

    constructor(ConstructorParams memory p) {
        _initAccessControl(p.owner, p.governance);
        if (p.affiliateFeeMax > MembraneConstants.MAX_AFFILIATE_FEE) {
            revert AffiliateFeeAboveCap(p.affiliateFeeMax, MembraneConstants.MAX_AFFILIATE_FEE);
        }
        collateral = Collateral(p.collateral);
        debtContract = Debt(p.debtContract);
        systemDiscounts = SystemDiscounts(p.systemDiscounts);
        oracle = IOracleMin(p.oracle);
        affiliateFeeMax = p.affiliateFeeMax;
        // Deploy default: 0 is the sentinel for "use the protocol default"
        // (MembraneDeploymentDefaults.DEBT_MINIMUM, ~$100 — sized above Ethereum
        // gas so liquidation stays economical). Keep this in step with the
        // LiquidationEngine's `liqDebtMinimum`, which defaults to the same value.
        debtMinimum = p.debtMinimum == 0 ? MembraneDeploymentDefaults.DEBT_MINIMUM : p.debtMinimum;
        liquidationStatLimit = p.liquidationStatLimit;
        currentPositionId = 1;

        // R65: the constructor enforces the same hard cap as the timelocked
        // path (`_applyConfigChange`, `cdp.base_interest_rate` and
        // `cdp.max_adaptive_rate`), with the same error. Before this a deploy
        // script could seed a maximum rate that no later change could set.
        if (p.baseInterestRate > MembraneConstants.MAX_INTEREST_RATE_BPS) {
            revert AffiliateFeeAboveCap(p.baseInterestRate, MembraneConstants.MAX_INTEREST_RATE_BPS);
        }
        if (p.maxAdaptiveRate > MembraneConstants.MAX_INTEREST_RATE_BPS) {
            revert AffiliateFeeAboveCap(p.maxAdaptiveRate, MembraneConstants.MAX_INTEREST_RATE_BPS);
        }

        // [Class D] Seed the rate-engine config. The constructor params
        // give sensible defaults; runtime tuning runs through the
        // timelocked `_applyConfigChange` paths below.
        ratesConfig = CdpInternal.RatesConfig({
            baseInterestRate: p.baseInterestRate == 0 ? 1e16 : p.baseInterestRate,
            maxAdaptiveRate: p.maxAdaptiveRate == 0 ? 1e18 : p.maxAdaptiveRate,
            minAdaptiveRate: 0,
            // Default adjustmentSpeed: 1.0 / year (DECIMAL_FRACTIONAL). At
            // this speed a 50% destination delta converges ~70% over a
            // year of continuous refreshes. Governance tunes via the
            // timelocked config-change path. Setting to zero disables
            // smoothing (rate jumps direct to destination) — enforced in
            // `CdpInternal.adaptiveSmoothRate` STEP 2a since Q58-A.
            adjustmentSpeed: MembraneConstants.DECIMAL_FRACTIONAL
        });

        // REMEDIATION (Major-C-1 + Phase O Stream 3.D) — peg target is now
        // the compile-time constant `CPC_TARGET_CREDIT_PRICE`; only the
        // mutable fallback snapshot remains, seeded to 1e18 so the
        // controller is a no-op until the on-chain CDT oracle (or
        // governance via `setCreditPrice`) pushes a live reading.
        creditPriceSnapshot = MembraneConstants.DECIMAL_FRACTIONAL;
    }

    // -----------------------------------------------------------------
    // Cross-organ wiring — one-shot initialize (Phase O Stream 3.A)
    // -----------------------------------------------------------------

    /// @notice One-shot cross-organ wiring. Owner-only and callable exactly
    ///         once. The legacy per-sibling setters were deleted; siblings
    ///         can only ever be changed via full-contract redeploy +
    ///         Stream-3.B migration. After this call the deployment script
    ///         invokes `renounceOwnership()` and the protocol graph is
    ///         frozen.
    ///
    /// @dev    Args in alphabetical order by sibling-contract name.
    ///         REQUIRED: `auction`, `liquidationEngine_`, `oracle_`,
    ///         `revenueDistributor_` (oracle and liqEngine are critical;
    ///         revDist is the bad-debt waterfall STEP 1; auction is the
    ///         counterparty for `recordPendingBadDebt`).
    ///         OPTIONAL (may be `address(0)`): `ltvDisco_`,
    ///         `transmuterJunior_`, `transmuterSenior_`. Integrations are
    ///         silently skipped when the address is zero — useful for
    ///         partial test graphs that don't stand up every sibling.
    function initialize(
        address auction,
        address liquidationEngine_,
        address ltvDisco_,
        address oracle_,
        address revenueDistributor_,
        address transmuterJunior_,
        address transmuterSenior_
    ) external onlyOwner {
        if (_initialized) revert AlreadyInitialized();
        if (auction == address(0)) revert ZeroAddress();
        if (liquidationEngine_ == address(0)) revert ZeroAddress();
        if (oracle_ == address(0)) revert ZeroAddress();
        if (revenueDistributor_ == address(0)) revert ZeroAddress();

        auctionContract = auction;
        liquidationEngine = ILiquidationEngine(liquidationEngine_);
        ltvDisco = ILtvDiscoQueueAuction(ltvDisco_);
        address prevOracle = address(oracle);
        oracle = IOracleMin(oracle_);
        revenueDistributor = IRevDistReserveAbsorber(revenueDistributor_);
        transmuterJunior = ITransmuterJuniorAbsorber(transmuterJunior_);
        transmuterSenior = ITransmuterSeniorAbsorber(transmuterSenior_);

        _initialized = true;
        emit OracleUpdated(prevOracle, oracle_);
        emit Initialized(msg.sender);
    }

    /// @notice One-shot wiring of the PointsSystem debt-action hook.
    ///         Launch-only: reverts once set, so post-renounce the points
    ///         wiring is frozen like the rest of the organ graph.
    function setPointsSystem(address pointsSystem_) external onlyOwner {
        if (pointsSystem != address(0)) revert AlreadyInitialized();
        if (pointsSystem_ == address(0)) revert ZeroAddress();
        pointsSystem = pointsSystem_;
        emit PointsSystemWired(pointsSystem_);
    }

    /// @notice Register the ERC20 for a Tokenfactory denom. Owner or wired LtvDisco.
    /// @dev    Required before `deposit / withdraw / repay / closePosition`
    ///         can move that denom's funds. Audit C-1 / C-2 / C-5. NOT
    ///         folded into `initialize` — this is per-asset onboarding,
    ///         not cross-organ wiring (Stream 1 territory).
    /// @dev AUTH: owner OR the wired LtvDisco identity (autonomous STEP BA-7
    ///      self-wire, AAW-R3). CREATE-ONCE: a denom's ERC20 is wired exactly
    ///      once — re-wire reverts `AssetTokenAlreadyWired`. INJECTIVE PER
    ///      SEGMENT: an ERC20 is wired under exactly one denom per LTV cap —
    ///      a second denom for the same (token, cap) reverts
    ///      `TokenAlreadyWired`, and the AUTONOMOUS caller may not add ANY
    ///      segment to an already-listed token (`AutonomousSegmentNotAllowed`;
    ///      this is the chokepoint BA-7 hits first, with no try/catch, so an
    ///      alias bootstrap of an owner-listed token aborts atomically before
    ///      LiqQueue/engine). The cap is the
    ///      one Collateral already holds for `denom`, so register the denom
    ///      on Collateral BEFORE wiring its token (deploy script and BA-5→BA-7
    ///      both do).
    function setAssetToken(bytes32 denom, address token) external {
        if (msg.sender != owner && msg.sender != address(ltvDisco)) revert NotOwner();
        if (address(assetToken[denom]) != address(0)) revert AssetTokenAlreadyWired(denom);
        // A zero token never wired anything, and must not claim a segment
        // key against every later zero-token call.
        if (token == address(0)) revert ZeroAddress();
        bytes32 first = firstDenomOfToken[token];
        if (first != bytes32(0) && msg.sender == address(ltvDisco)) {
            revert AutonomousSegmentNotAllowed(token, first);
        }
        bytes32 seg = segmentKey(token, _ltvCapOf(denom));
        bytes32 existing = denomOfSegment[seg];
        if (existing != bytes32(0)) revert TokenAlreadyWired(token, existing);
        denomOfSegment[seg] = denom;
        if (first == bytes32(0)) firstDenomOfToken[token] = denom;
        assetToken[denom] = IERC20(token);
        // Capture native decimals for supply-cap unit normalization (mirrors
        // LtvDisco STEP BA-1). Try/catch: `decimals()` is OPTIONAL in ERC20;
        // a non-answering token defaults to 18 (identity).
        uint8 dec = 18;
        if (token.code.length > 0) {
            try IERC20DecimalsMin(token).decimals() returns (uint8 d) {
                dec = d;
            } catch {}
        }
        assetDecimals[denom] = dec;
        emit AssetTokenUpdated(denom, address(0), token);
    }

    /// @notice The segment key `(token, ltvCap)` the injectivity guard uses.
    function segmentKey(address token, uint256 ltvCap) public pure returns (bytes32) {
        return keccak256(abi.encode(token, ltvCap));
    }

    /// @notice `denom`'s segment key as the guard sees it NOW (its wired token
    ///         and the cap Collateral currently reports). Deploy conformance
    ///         asserts `denomOfSegment[segmentOf(d)] == d` for every listing,
    ///         (a denom wired before its Collateral registration reads the
    ///         default cap, the same segment a default listing lands in).
    function segmentOf(bytes32 denom) external view returns (bytes32) {
        return segmentKey(address(assetToken[denom]), _ltvCapOf(denom));
    }

    /// @dev The listing's LTV cap as `collateral.ltvCap(denom)` reports it.
    ///      TOLERANT staticcall: no Collateral wired, no code, a Collateral
    ///      that predates the cap field, or an unregistered denom (the real
    ///      one reverts `AssetNotRegistered`) all read as the DEFAULT cap
    ///      (`MAX_LTV_HARD_CAP`, which is also what Collateral normalises a
    ///      `0` listing to) — so a denom wired before it is registered, and a
    ///      registered default listing, share ONE segment. Without this
    ///      normalisation a label wired before registration read as cap 0
    ///      and slipped past a registered listing of the same token at the
    ///      default cap (integration defect, 2026-09-20).
    function _ltvCapOf(bytes32 denom) internal view returns (uint256 cap) {
        address c = address(collateral);
        if (c.code.length != 0) {
            (bool ok, bytes memory ret) = c.staticcall(abi.encodeWithSignature("ltvCap(bytes32)", denom));
            if (ok && ret.length >= 32) cap = abi.decode(ret, (uint256));
        }
        if (cap == 0) cap = MembraneConstants.MAX_LTV_HARD_CAP;
    }

    // -----------------------------------------------------------------
    // Collateral custody isolation — config (net-new; owner-only)
    // -----------------------------------------------------------------

    /// @notice Set the EIP-1167 implementation new custody clones point at.
    ///         Only affects clones minted AFTER this call — existing clones
    ///         are immutable.
    /// @dev    NON-ZERO REQUIRED (2026-09-19). Unsetting the implementation is
    ///         not a legitimate operation: with custody default-ON it is the
    ///         only way to reach the state `_custodyMintable() == false`, in
    ///         which {_reconcileCustody}'s promote branch silently early-
    ///         returns and leaves an above-floor position POOLED. That
    ///         early-return exists to keep a missing wire from bricking the
    ///         capital path on a mis-deployed system, NOT to absorb a live
    ///         misconfiguration of a running one. Rejecting zero here makes the
    ///         un-mintable state unreachable after a correct deploy, so the
    ///         early-return can never hide anything.
    function setUsdcCustodyImpl(address impl) external onlyOwner {
        if (impl == address(0)) revert ZeroAddress();
        address prev = usdcCustodyImpl;
        usdcCustodyImpl = impl;
        emit UsdcCustodyImplUpdated(prev, impl);
    }

    // DELETED 2026-09-18 (owner ruling: "there is no need for exemptions"):
    //   function setCustodyExempt(bytes32 denom, bool exempt) external onlyOwner
    // and, before it, `setCustodiedDenom(bytes32,bool)`. Custody has NO admin
    // parameter. This is a reduction of the capital-loss surface, not a
    // convenience cut: the deleted setter was the only thing that could flip
    // {isCustodiedDenom} from true to FALSE, and doing so on a denom whose
    // positions held clone balances made the next `withdraw` / `closePosition`
    // pay from the shared pool while the funds sat in the clone (payout at
    // STEP 3 / STEP 6 precedes `_reconcileCustody` at STEP 3.5 / STEP 6.5).
    // With the setter gone and `setAssetToken` create-once, the predicate is
    // MONOTONIC and that ordering can no longer be exploited.
    //
    // The `CustodyConfigInvalid` guard the old setter carried is likewise gone
    // on purpose: its precondition ("no custodied denom without a wired
    // ERC20") is now the whole of {isCustodiedDenom}.

    /// @notice Recipient of an unsold frozen-USDC clone routed to bad debt.
    function setProtocolTreasury(address treasury) external onlyOwner {
        address prev = protocolTreasury;
        protocolTreasury = treasury;
        emit ProtocolTreasuryUpdated(prev, treasury);
    }

    /// @notice Set the pluggable sell-wall router (liquidation step 5).
    function setSellWallRouter(address router) external onlyOwner {
        address prev = sellWallRouter;
        sellWallRouter = router;
        emit SellWallRouterUpdated(prev, router);
    }

    /// @notice Reconcile custody for an existing position using the same $5
    ///         floor as deposit/withdraw; return the attached clone or zero.
    /// @dev    Owner ruling 2026-09-08: explicit creation cannot bypass the
    ///         floor. Deposits approve the CDP — ALL of them, first or
    ///         fiftieth, isolated or not (owner ruling 2026-09-19; this line
    ///         used to say already-isolated deposits approve the clone, which
    ///         was true of the `pullIn` routing {deposit} no longer uses) — and
    ///         promote automatically when eligible.
    ///         Permissionless, with the same reentrancy guard as other paths
    ///         that move pooled collateral into or out of custody.
    function ensureUsdcCustody(uint256 positionId) external nonReentrant returns (address clone) {
        StoredPosition storage p = _positions[positionId];
        if (!p.exists) revert PositionNotFound(positionId);
        _reconcileCustody(positionId, p);
        return custodyOf[positionId];
    }

    /// @notice BACKWARD-COMPAT SHIM for the pre-generalization getter name.
    ///         Reads the same one-clone-per-position registry as {custodyOf}.
    /// @dev    Retained because off-chain readers and the existing test suite
    ///         address the mapping by its old name. No separate state.
    function usdcCustodyOf(uint256 positionId) external view returns (address) {
        return custodyOf[positionId];
    }

    /// @notice REMEDIATION (CDP-rates-cpc-oracle): governance fallback
    ///         for the CPC credit-price snapshot. Used ONLY when the
    ///         oracle path (`oracle.getPrice(cdtDenom)`) reverts or
    ///         reports the price as unsafe. Otherwise the on-chain
    ///         oracle drives the controller.
    function setCreditPrice(uint256 priceFractional) external onlyOwnerOrGovernance {
        creditPriceSnapshot = priceFractional;
    }

    /// @notice REMEDIATION (CDP-rates-cpc-oracle): register the oracle
    ///         key under which the CDT price is published. Setting to
    ///         zero disables the oracle path (the controller falls back
    ///         to `creditPriceSnapshot`).
    function setCdtDenom(bytes32 denom) external onlyOwner {
        cdtDenom = denom;
    }

    /// @notice Stream 3 fixed-rate port — wire the Transmuter contract
    ///         used for the peg-debt CDT→USDC swap. Owner-only.
    /// @dev    Setting to `address(0)` re-disables the peg path — any
    ///         subsequent `increaseDebt(...,pegDebt=true,...)` reverts
    ///         with `TransmuterNotWired`.
    function setTransmuterForPeg(address transmuter_) external onlyOwner {
        transmuterForPeg = ITransmuterPegSwap(transmuter_);
    }

    /// @notice Wire the avoidance-rate source that feeds the adaptive-rate
    ///         DESTINATION. Owner-only, SET-ONCE.
    /// @dev    SET-ONCE following the RevenueDistributor sink house style
    ///         (`SinkAlreadyWired`): re-pointing a wired source is forbidden
    ///         so the rate destination cannot be silently swapped out from
    ///         under live positions. Reverts `ZeroAddress` on a zero arg and
    ///         `AvoidanceRateSourceAlreadyWired` on a second set. Until this
    ///         is wired (the pre-W3 state) the destination falls back to
    ///         `ratesConfig.baseInterestRate`. See HP-35 / HP-35b.
    function setAvoidanceRateSource(address source) external onlyOwner {
        if (source == address(0)) revert ZeroAddress();
        if (avoidanceRateSource != address(0)) revert AvoidanceRateSourceAlreadyWired();
        avoidanceRateSource = source;
        emit AvoidanceRateSourceSet(source);
    }

    /// @notice Wire the fixed-rate (floor-loan) module. Owner-only, SET-ONCE.
    /// @dev    Q85, capital-loss row Q85.FD-2. SET-ONCE so the address that
    ///         may draw fixed-rate debt and that receives the interest excess
    ///         can never be re-pointed under live loans. Wiring it does not
    ///         let the module touch a position: a draw still needs the
    ///         position owner's `positionOperator` approval.
    function setFixedRateModule(address module) external onlyOwner {
        if (module == address(0)) revert ZeroAddress();
        if (fixedRateModule != address(0)) revert FixedRateModuleAlreadyWired();
        fixedRateModule = module;
        emit FixedRateModuleSet(module);
    }

    /// @notice Wire the LiquidityStressController (R16). Owner-only,
    ///         SET-ONCE (same house style as `setAvoidanceRateSource`).
    function setStressController(address controller) external onlyOwner {
        if (controller == address(0)) revert ZeroAddress();
        // try/catch cannot catch a call to a codeless address, and this slot
        // is SET-ONCE: an EOA here would brick every checkpointed flow forever.
        if (controller.code.length == 0) revert StressControllerNotContract();
        if (stressController != address(0)) revert StressControllerAlreadyWired();
        stressController = controller;
        emit StressControllerSet(controller);
    }

    /// @notice Wire the CuratorAllocator whose measured-principal ledger
    ///         authorizes carry coverage and whose callbacks maintain the
    ///         bounded liquidation-recall pointers. Owner-only, SET-ONCE.
    function setCuratorAllocator(address allocator_) external onlyOwner {
        if (allocator_ == address(0)) revert ZeroAddress();
        if (curatorAllocator != address(0)) revert CuratorAllocatorAlreadyWired();
        if (allocator_.code.length == 0) revert MissingContractCode(allocator_);
        address configuredCdp;
        try ICuratorAllocatorCoverage(allocator_).cdp() returns (address configured) {
            configuredCdp = configured;
        } catch {
            revert InvalidCuratorAllocatorWiring(allocator_, address(0));
        }
        if (configuredCdp != address(0) && configuredCdp != address(this)) {
            revert InvalidCuratorAllocatorWiring(allocator_, configuredCdp);
        }
        curatorAllocator = allocator_;
        emit CuratorAllocatorSet(allocator_);
    }

    // REMEDIATION (Phase O Stream 3.D — `setCpcTargetCreditPrice` deletion).
    // The CPC peg target is now the compile-time `CPC_TARGET_CREDIT_PRICE`
    // constant. Prior NatSpec preserved on the constant declaration above.

    // REMEDIATION (Stream 3.D revert — autonomous-freeze flag deletion).
    // `tryClearBasketFreeze`, `_assertCollateralRateAlignmentExternal`,
    // and the try/catch wrapper around `_assertCollateralRateAlignment`
    // are deleted. Invariant breaches now revert the current tx; nothing
    // persists. There is therefore nothing to "clear".

    /// @notice Owner-only cap upsert. `cap <= 1e18` is a WAD basket-share
    ///         ratio; `cap > 1e18` is an absolute ceiling in CANONICAL
    ///         18-dec units (e.g. 10M of a 6-dec token = `10_000_000e18`,
    ///         NOT `10_000_000e6` — see `_enforceSupplyCap`).
    function registerSupplyCap(bytes32 denom, uint256 cap) external onlyOwner {
        _writeSupplyCap(denom, cap);
    }

    /// @notice HP-41 — wire the SET-ONCE deposit-vote cap writer
    ///         (`DiscoCapVoting`). Owner-only, SET-ONCE, following the
    ///         `setAvoidanceRateSource` house style: reverts `ZeroAddress` on a
    ///         zero arg and `SupplyCapVoterAlreadyWired` on a second set, so the
    ///         cap-setter cannot be silently swapped under live collateral.
    function setSupplyCapVoter(address voter) external onlyOwner {
        if (voter == address(0)) revert ZeroAddress();
        if (supplyCapVoter != address(0)) revert SupplyCapVoterAlreadyWired();
        supplyCapVoter = voter;
        emit SupplyCapVoterSet(voter);
    }

    /// @notice HP-41 — apply a deposit-weighted voted supply cap. Callable only
    ///         by the wired `supplyCapVoter`. The overflow-sanity bound is
    ///         re-enforced here (defense in depth: even a compromised voting
    ///         contract cannot push a garbage cap above
    ///         `SUPPLY_CAP_SANITY_BOUND`). That bound is NOT an economic
    ///         ceiling — cap risk is bounded by the voting contract's
    ///         increase-only rate limit and by the deposit-weighted vote
    ///         itself. Upserts the cap without disturbing the live
    ///         `current` / `debt_total` accounting. Unit convention matches
    ///         `registerSupplyCap`: `cap > 1e18` is an absolute ceiling in
    ///         CANONICAL 18-dec units (decimals-normalized), `cap <= 1e18`
    ///         a WAD basket-share ratio. `DiscoCapVoting`'s relative glide
    ///         (±20%/period of the prior cap) is unit-agnostic.
    function setVotedSupplyCap(bytes32 denom, uint256 cap) external {
        if (msg.sender != supplyCapVoter) revert NotSupplyCapVoter(msg.sender);
        if (cap > MembraneConstants.SUPPLY_CAP_SANITY_BOUND) {
            revert SupplyCapAboveSanityBound(cap, MembraneConstants.SUPPLY_CAP_SANITY_BOUND);
        }
        _writeSupplyCap(denom, cap);
        emit VotedSupplyCapApplied(denom, cap);
    }

    /// @dev Upsert a supply cap for `denom`. An existing cap updates only the
    ///      `cap` field.
    ///      R64: a NEW entry starts from what is already there. An asset
    ///      onboarded after launch has no entry until its first Disco cap vote
    ///      lands, and collateral and debt can be booked before that. Both are
    ///      tracked for every asset with or without an entry:
    ///      `collateralRateAssurance[denom]` is written beside `current` at
    ///      every site, and `totalBorrowedAgainstAsset[denom]` beside
    ///      `debt_total`, each with the same amount. Starting a new entry at
    ///      zero left everything booked before the vote out of the count for
    ///      ever. For an asset with nothing booked yet both read zero, so the
    ///      launch path (`registerSupplyCap` before any deposit) is unchanged.
    function _writeSupplyCap(bytes32 denom, uint256 cap) internal {
        if (supplyCapIndex[denom] == 0) {
            supplyCaps.push(
                SupplyCap({
                    asset_denom: denom,
                    cap: cap,
                    current: collateralRateAssurance[denom],
                    debt_total: totalBorrowedAgainstAsset[denom]
                })
            );
            supplyCapIndex[denom] = supplyCaps.length;
        } else {
            supplyCaps[supplyCapIndex[denom] - 1].cap = cap;
        }
    }

    // REMEDIATION (Phase O Stream 3.D — `setLentIntoTrancheValue` /
    // `setLentIntoTrancheView` deletion). The CDP derives the
    // onboarding-window borrow cap autonomously from the wired Transmuter
    // via `ITransmuterTrancheView.trancheTotalStaked(asset)`. The legacy
    // owner-set shim store + Stream-3.C test-compat short-circuit are
    // removed. When the Transmuter is unwired or the view reverts the
    // CDP falls back to zero — which preserves the strict "no borrow
    // during onboarding without tranche backing" semantic from
    // `AUTONOMOUS_COLLATERAL.md §3`.
    function _lentIntoTranche(bytes32 asset) internal view returns (uint256) {
        // [STEP 1] resolve the wired Transmuter. Both absorber pointers
        // hit the same Transmuter contract per `initialize`; we read
        // through the junior pointer with a senior fallback.
        address t = address(transmuterJunior);
        if (t == address(0)) {
            t = address(transmuterSenior);
        }
        if (t == address(0)) return 0;
        // [STEP 2] live read with defence-in-depth try/catch. A future
        // Transmuter version that drops the view degrades to zero
        // instead of bricking borrows during onboarding.
        try ITransmuterTrancheView(t).trancheTotalStaked(asset) returns (uint256 staked) {
            return staked;
        } catch {
            return 0;
        }
    }

    // REMEDIATION (Stream 3.D revert): `_recordFreeze` / `_recordUnfreeze`
    // are deleted alongside the persistent freeze flag they served. The
    // `freezeTimer` storage and the `POST_FREEZE_LIQUIDATION_GRACE_S`
    // grace gate remain, since the per-asset bad-debt freeze path
    // (`bad_debt_freeze[asset]`) still uses them.

    // REMEDIATION (Phase O Stream 3.D — finalisation): the Stream-3.C
    // test-compat shims (`setBasketFrozen`, `basketFrozen()`,
    // `setLentIntoTrancheValue`, `setLentIntoTrancheView`, and their
    // backing storage `_lentIntoTrancheStore` / `_useLentIntoTrancheStore`)
    // remain deleted. The onboarding-window borrow cap is derived from
    // the live `ITransmuterTrancheView`. Tests reach the same state via
    // real Transmuter stubs (`MockJunior`/`MockSenior` implementing
    // `ITransmuterTrancheView`).

    // -----------------------------------------------------------------
    // Position operators (PORT-ONLY periphery enablement)
    // -----------------------------------------------------------------

    /// @notice Grant or revoke `operator` the right to act on the caller's
    ///         positions (borrow / withdraw on their behalf). Opt-in, blanket,
    ///         per-owner consent — the ERC-721 `setApprovalForAll` analogue.
    ///         Outbound funds from operator-driven borrow/withdraw are routed
    ///         to the position OWNER (not the operator), so an operator such as
    ///         `CdpRouter` never custodies the owner's CDT or collateral.
    /// @dev    PORT-ONLY periphery-enablement (position operators) — no Rust
    ///         counterpart; excluded from parity audits. Owner-approved 2026-07-06.
    ///         No auth beyond `msg.sender` being the granting owner.
    function setPositionOperator(address operator, bool approved) external {
        if (operator == address(0)) revert ZeroAddress();
        positionOperator[msg.sender][operator] = approved;
        emit PositionOperatorSet(msg.sender, operator, approved);
    }

    /// @notice Grant or revoke a position operator using an EIP-712 signature.
    /// @dev    Anyone may relay the permit. The owner-specific nonce makes each
    ///         signature single-use; the EIP-712 domain prevents replay across
    ///         chains or Cdp deployments. This preserves the same approval
    ///         state and event as `setPositionOperator`.
    function permitPositionOperator(
        address owner,
        address operator,
        bool approved,
        uint256 deadline,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external {
        if (owner == address(0) || operator == address(0)) revert ZeroAddress();
        if (block.timestamp > deadline) revert PositionOperatorPermitExpired(deadline);

        uint256 nonce = positionOperatorNonces[owner];
        bytes32 structHash =
            keccak256(abi.encode(PERMIT_POSITION_OPERATOR_TYPEHASH, owner, operator, approved, nonce, deadline));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR(), structHash));
        (address signer, ECDSA.RecoverError recoverError,) = ECDSA.tryRecover(digest, v, r, s);
        if (recoverError != ECDSA.RecoverError.NoError || signer != owner) {
            revert PositionOperatorInvalidSigner(signer, owner);
        }

        positionOperatorNonces[owner] = nonce + 1;
        positionOperator[owner][operator] = approved;
        emit PositionOperatorSet(owner, operator, approved);
    }

    /// @notice EIP-712 domain separator for position-operator permits.
    /// @dev    Recomputed so signatures remain fork-safe if `block.chainid`
    ///         changes. `address(this)` prevents cross-deployment replay.
    function DOMAIN_SEPARATOR() public view returns (bytes32) {
        return keccak256(
            abi.encode(_EIP712_DOMAIN_TYPEHASH, _EIP712_NAME_HASH, _EIP712_VERSION_HASH, block.chainid, address(this))
        );
    }

    /// @notice True when `msg.sender` may act on a position owned by
    ///         `positionOwner` — either as the owner directly or as an
    ///         approved operator.
    /// @dev    PORT-ONLY periphery-enablement (position operators) — no Rust
    ///         counterpart; excluded from parity audits. Owner-approved 2026-07-06.
    function _authorizedFor(address positionOwner) internal view returns (bool) {
        return msg.sender == positionOwner || positionOperator[positionOwner][msg.sender];
    }

    // -----------------------------------------------------------------
    // Action — Deposit (cdp.qnt:550-601)
    // -----------------------------------------------------------------

    /// @notice Deposit `funds` into a position owned by `positionOwner`.
    ///
    /// @dev    FLOW:
    ///         1. Validate funds + position id (allocate fresh if 0).
    ///         2. Pull each `funds[i]` via `Tokenfactory.pull` (C-2).
    ///         3. Merge into position-level collateral list (Quint
    ///            `merge_fund`).
    ///         4. Increment `collateralRateAssurance[denom]` and
    ///            `supplyCaps[idx].current`; enforce ratio cap (parity C-6).
    ///         5. Run rate-assurance invariant.
    function deposit(uint256 positionId, address positionOwner, CdpInternal.Fund[] calldata funds)
        external
        nonReentrant
        notFrozen
        returns (uint256 finalPositionId)
    {
        if (funds.length == 0) revert EmptyFunds();
        if (positionOwner == address(0)) revert ZeroAddress();
        CdpInternal.assertNoDuplicateFunds(funds);
        if (userPositionIds[positionOwner].length >= MAX_POSITIONS_AMOUNT && positionId == 0) {
            revert TooManyPositions();
        }

        // [STEP 1: position resolution]
        // Allocate a fresh id (sentinel 0) or look up an existing one.
        // PORT NOTE: position id 0 is the "create-new" sentinel, so the
        // counter is seeded to 1 and uses post-increment — see Min-2/4.
        bool isNew = positionId == 0;
        if (isNew) {
            finalPositionId = currentPositionId++;
            userPositionIds[positionOwner].push(finalPositionId);
            StoredPosition storage np = _positions[finalPositionId];
            np.position_id = finalPositionId;
            np.owner = positionOwner;
            np.exists = true;
            np.lastAccrued = uint64(block.timestamp);
        } else {
            finalPositionId = positionId;
            StoredPosition storage existing = _positions[positionId];
            if (!existing.exists || existing.owner != positionOwner) {
                revert PositionNotFound(positionId);
            }
        }

        StoredPosition storage p = _positions[finalPositionId];
        // [/STEP 1]

        // [STEP 1.5: pin the LTV line, then take the PRE-op solvency reading.]
        // Owner approval 2026-09-22: Invariant B is now a NO-WORSE rule, so
        // the pre reading must be taken before any mutation AND after the
        // glide is pinned for the tx. A deposit can only improve the ratio, so
        // in practice this makes the assert unconditionally passable here —
        // which is the point: depositing collateral is a CURE for an
        // underwater position and must never be blocked by it.
        _pokeLtvGlides(p);
        (uint256 preDebt, uint256 preColl) = _solvencyPair(p);
        // [/STEP 1.5]

        // [STEP 2: pull collateral and merge per-asset]
        // Per Translation Rule 1, the Quint Msg_BankSend abstraction
        // becomes a synchronous safeTransferFrom on EVM. Audit C-2:
        // previously the position was credited with zero asset movement.
        // Rust ref: positions.rs:142 (deposit).
        for (uint256 i = 0; i < funds.length; ++i) {
            CdpInternal.Fund calldata f = funds[i];
            if (f.amount == 0) revert ZeroAmount();

            IERC20 token = assetToken[f.denom];
            // F3 (audit): collateral must be a registered token. Previously a
            // denom with no ERC20 mapping was credited "accounting-only" with
            // ZERO asset movement — a phantom-collateral mint vector and a
            // divergence from the Rust source (`assert_basket_assets` rejects
            // unconfigured assets). A Collateral-registered asset whose ERC20
            // isn't wired yet is an owner-only `setAssetToken` step, not a user
            // deposit path.
            if (address(token) == address(0)) revert UnregisteredCollateral(f.denom);

            // F4 (audit): credit the amount ACTUALLY RECEIVED, not the nominal
            // `f.amount`. A fee-on-transfer token delivers less than requested;
            // crediting the nominal amount would over-collateralize the position
            // versus the vault's real balance and under-collateralize the
            // protocol. Measure the balance delta across the pull.
            //
            // USDC-isolation (net-new): a custodied denom is pulled into the
            // position's per-position clone instead of the pooled CDP balance.
            // The clone reports its own balance-delta; downstream accounting
            // (CAsset amount, rate-assurance, supply cap) is identical to the
            // pooled path — only physical custody differs.
            //
            // THE USER ONLY EVER APPROVES THE CDP (owner ruling 2026-09-19).
            // Every deposit — pooled or custodied, first or fiftieth — pulls
            // from the depositor to THIS contract under the ordinary
            // `approve(cdp)` flow. When the position is already isolated the
            // funds are then moved on into its clone INTERNALLY.
            //
            // WHAT THIS REPLACES, and why it had to go: the previous shape
            // called `IPositionCustody(clone).pullIn(token, msg.sender, amount)`
            // for an already-isolated position, and `pullIn` does
            // `safeTransferFrom(from, address(this) /* the CLONE */)`. That
            // demanded an allowance against a PER-POSITION address that does
            // not exist until the position does and is discoverable only by
            // reading `custodyOf` — an integration break severe enough that it
            // is why custody registration was deferred in the first place
            // (commit 74b0c183). Under default-on custody it would have hit
            // every depositor on every top-up, not a configured minority.
            //
            // The internal leg reuses {_reconcileCustody}'s PROMOTE pattern
            // exactly — raw-transfer, then `syncIn` — because the funds move
            // from this contract's own pool, where no allowance exists and none
            // should be required.
            //
            // FEE-ON-TRANSFER: `credited` is still measured as the balance
            // DELTA this contract actually received (F4), never the nominal
            // `f.amount`, so a skimming token can never over-collateralize the
            // position. The clone leg then forwards `credited` and lets
            // `syncIn` credit the clone's own landed delta, so the clone's
            // ledger likewise tracks physical reality. A token that skims a
            // SECOND time on the internal hop leaves the clone holding
            // fractionally less than the position's recorded collateral — the
            // pre-existing PROMOTE branch has exactly that shortfall for
            // exactly that reason, and it is documented as the FEE-ON-TRANSFER
            // CAVEAT on {_reconcileCustody}. This deposit leg inherits that
            // caveat; it does not introduce a new one.
            //
            // BUT THE TREE AS A WHOLE DID INTRODUCE ONE, on a different path,
            // and it is now fixed — do not read this paragraph as covering it.
            // The FROZEN-ONLY LOT lets a healthy custodied entry SURVIVE a
            // blacklist-auction settlement, and a surviving over-recorded entry
            // is a live claim on the SHARED POOL at the next promote (before
            // the change, settlement stripped every custodied entry, so the
            // shortfall died with the record). {extractFrozenCollateral} STEP 1
            // therefore writes each evacuated entry's `asset_amount` down to
            // the amount that actually landed in the pool, with the matching
            // `collateralRateAssurance` / supply-cap decrements.
            //
            // A custodied denom on a NOT-yet-isolated position (first deposit,
            // or one still under CUSTODY_VALUE_FLOOR) simply stays pooled here.
            // Minting a clone in this loop would defeat the floor: every dust
            // deposit would create a permanent, EIP-6780-undestroyable clone.
            // STEP 2.5 below promotes and migrates the pooled funds once the
            // position is actually worth isolating.
            uint256 credited;
            {
                uint256 balBefore = token.balanceOf(address(this));
                Tokenfactory.pull(token, msg.sender, address(this), f.amount);
                credited = token.balanceOf(address(this)) - balBefore;
            }
            if (credited == 0) revert ZeroAmount();

            address existingClone = isCustodiedDenom(f.denom) ? custodyOf[finalPositionId] : address(0);
            if (existingClone != address(0)) {
                Tokenfactory.send(token, existingClone, credited);
                IPositionCustody(existingClone).syncIn(address(token));
            }

            // Read fresh max-LTV from Collateral per AUTONOMOUS_COLLATERAL.md §1.
            uint256 ltv = address(collateral) != address(0)
                ? collateral.currentMaxLTV(f.denom)
                : MembraneConstants.MAX_LTV_HARD_CAP;
            // PORT-ONLY (owner-ruled 2026-08-12): borrow LTV sits a fixed gap
            // below max LTV — the partial-liquidation restore hysteresis.
            uint256 bltv = ltv > MembraneConstants.BORROW_LTV_GAP
                ? ltv - MembraneConstants.BORROW_LTV_GAP
                : 0;
            // D1 fix (sensory 2026-08-14): inherit the delay-threshold band
            // from the registry like the LTV fields — hardcoding 0 here left
            // the entire timer subsystem unreachable on every deploy.
            uint256 ttd = address(collateral) != address(0)
                ? collateral.currentThresholdToDelay(f.denom)
                : 0;

            // Merge into stored collateral list (Quint merge_fund).
            uint256 idx = _findStoredCassetIdx(p, f.denom);
            if (idx == type(uint256).max) {
                if (p.collateral_assets.length >= MAX_COLLATERAL_ASSETS) {
                    revert TooManyCollateralAssets(MAX_COLLATERAL_ASSETS);
                }
                // PORT-ONLY (owner-ruled 2026-09-17/19; SCI-A2): a position holds
                // delayed collateral OR no-delay collateral (asset LTV cap above
                // the 90% hard cap), never both — "if you cancel delay it has to
                // be for the full position" — so a no-delay position's zero
                // window is exact instead of a value-weighted blend. This is the ONLY site where a new
                // denom enters a position (every other path only reduces), and
                // labels are immutable, so checking against entry 0 covers the
                // whole list by induction. Reverts in Collateral
                // (`MixedDelayClassCollateral`) to stay off this contract's
                // bytecode.
                if (p.collateral_assets.length != 0 && address(collateral) != address(0)) {
                    collateral.requireSameCollateralClass(p.collateral_assets[0].asset_denom, f.denom);
                }
                p.collateral_assets.push(
                    CdpInternal.CAsset({
                        asset_denom: f.denom,
                        asset_amount: credited,
                        max_borrow_LTV: bltv,
                        max_LTV: ltv,
                        rate_index: MembraneConstants.DECIMAL_FRACTIONAL,
                        peg_rate_index: MembraneConstants.DECIMAL_FRACTIONAL,
                        max_threshold_to_delay: ttd
                    })
                );
            } else {
                p.collateral_assets[idx].asset_amount += credited;
                p.collateral_assets[idx].max_LTV = ltv;
                p.collateral_assets[idx].max_borrow_LTV = bltv;
                p.collateral_assets[idx].max_threshold_to_delay = ttd;
            }

            collateralRateAssurance[f.denom] += credited;
            if (supplyCapIndex[f.denom] != 0) {
                SupplyCap storage sc = supplyCaps[supplyCapIndex[f.denom] - 1];
                sc.current += credited;
                _enforceSupplyCap(sc);
            }
            emit Deposit(positionOwner, finalPositionId, f.denom, credited);
        }
        // [/STEP 2]

        // [STEP 2.4: LTV refresh for EVERY denom, not just the deposited one.]
        // OWNER RULING 2026-09-22 (LTV change cap) + parity-audit row 5c: STEP 2
        // above writes `max_LTV`/`max_borrow_LTV`/`max_threshold_to_delay` only
        // for the denoms in THIS deposit, so a mixed-collateral position kept a
        // stale line on every other entry until it happened to be deposited into
        // or withdrawn from. That is the same stale-snapshot class the glide is
        // meant to close, and it is worse in both directions once the line
        // moves gradually. `_refreshLtvFromCollateral` also pokes each denom's
        // glide, so a deposit is a valid crank for the whole position.
        // The BORROW_LTV_GAP derivation is unchanged — it lives in the helper.
        _refreshLtvFromCollateral(p);
        // [/STEP 2.4]

        // [STEP 2.5: custody reconciliation — promote across the floor.]
        // Physical-only (see {_reconcileCustody}): moves tokens between the
        // shared pool and the position's clone without touching any accounting,
        // so it is safe to run before the alignment and solvency asserts below.
        _reconcileCustody(finalPositionId, p);
        // [/STEP 2.5]

        // [STEP 3: rate-assurance]
        _assertCollateralRateAlignment();
        // [/STEP 3]

        // [STEP 4: Invariant B — post-op per-position solvency (no-worse).]
        _assertPositionSolventPostOp(p, preDebt, preColl);
    }

    // -----------------------------------------------------------------
    // Action — Withdraw (cdp.qnt:643-687)
    // -----------------------------------------------------------------

    /// @notice Withdraw `funds` from a position the caller owns.
    /// @dev    Audit C-3 — prices are now oracle-resolved internally.
    ///         Audit Class A — collateral is pushed via `Tokenfactory.send`.
    ///         Audit M-6 — zero-amount entries are spliced out.
    ///         Parity C-5 — each touched asset must be price-safe.
    function withdraw(uint256 positionId, CdpInternal.Fund[] calldata funds)
        external
        nonReentrant
        notFrozen
    {
        if (funds.length == 0) revert EmptyFunds();
        CdpInternal.assertNoDuplicateFunds(funds);
        StoredPosition storage p = _positions[positionId];
        // PORT-ONLY periphery-enablement (position operators): owner OR an
        // approved operator may withdraw; collateral is routed to the OWNER
        // below (never the operator). No Rust counterpart; excluded from
        // parity audits. Owner-approved 2026-07-06.
        if (!p.exists || !_authorizedFor(p.owner)) revert PositionNotFound(positionId);

        // [STEP 0.5: pin the LTV line, then take the PRE-op reading.]
        // Owner approval 2026-09-22 (Invariant B no-worse rule). A withdraw
        // worsens the ratio by construction, so this caller's behaviour is
        // UNCHANGED — it reverts on an under-collateralized result exactly as
        // it did before. It routes through the same helper so there is one
        // rule, not two.
        _pokeLtvGlides(p);
        (uint256 preDebt, uint256 preColl) = _solvencyPair(p);
        // [/STEP 0.5]

        // [STEP 1: per-asset gates]
        // (a) onboarding-window lock per AUTONOMOUS_COLLATERAL §2/§3.
        // (b) oracle circuit-breaker per parity C-5: `oracle.isPriceSafe`.
        for (uint256 i = 0; i < funds.length; ++i) {
            if (address(collateral) != address(0)) {
                collateral.requireWithdrawAllowed(funds[i].denom);
            }
            _requirePriceSafe(funds[i].denom);
        }
        // [/STEP 1]

        // [STEP 2: accrue interest before any state change]
        // Rust `positions.rs:413` calls `accrue` *before* the withdraw
        // mutation so the solvency check at the end runs against the
        // up-to-date debt.
        _accruePosition(p);
        // [/STEP 2]

        // [STEP 3: validate availability, decrement, push tokens]
        for (uint256 i = 0; i < funds.length; ++i) {
            uint256 idx = _findStoredCassetIdx(p, funds[i].denom);
            if (idx == type(uint256).max) revert AssetNotInBasket(funds[i].denom);
            if (p.collateral_assets[idx].asset_amount < funds[i].amount) {
                revert AssetNotInBasket(funds[i].denom);
            }
            p.collateral_assets[idx].asset_amount -= funds[i].amount;

            // Audit M-6 — splice the entry out when fully drained, else
            // the array grows unboundedly across deposit/withdraw cycles
            // and eventually DoSes the position.
            if (p.collateral_assets[idx].asset_amount == 0) {
                _spliceCollateralEntry(p, idx);
            }

            collateralRateAssurance[funds[i].denom] = CdpInternal.satSub(
                collateralRateAssurance[funds[i].denom], funds[i].amount
            );
            if (supplyCapIndex[funds[i].denom] != 0) {
                SupplyCap storage sc = supplyCaps[supplyCapIndex[funds[i].denom] - 1];
                sc.current = CdpInternal.satSub(sc.current, funds[i].amount);
                // Parity C-6 — even post-decrement we re-check the cap;
                // it's a no-op in the common case (decrement always moves
                // toward the cap) but matters when `cap` is being held
                // close to the line during governance edits.
                _enforceSupplyCap(sc);
            }

            // [Class A] Push collateral back to the position OWNER. A custodied
            // denom comes out of the position's clone (USDC-isolation); a
            // blacklisted clone makes only THIS position's USDC withdrawal
            // revert, leaving the rest of the vault unaffected.
            // PORT-ONLY periphery-enablement (position operators): recipient is
            // p.owner, not msg.sender. Behavior-identical for direct owners
            // (msg.sender == p.owner); for operator calls collateral goes
            // straight to the owner so an operator never custodies it. No Rust
            // counterpart; excluded from parity audits. Owner-approved 2026-07-06.
            // HYBRID ROUTING (custody floor): a custodied denom exits the
            // position's clone when it HAS one, and the shared pool otherwise.
            // The no-clone case is no longer an error: below
            // CUSTODY_VALUE_FLOOR the collateral never left the pool, and
            // reverting `NoUsdcCustody` here would make a sub-floor position's
            // own deposit permanently un-withdrawable.
            address wClone = isCustodiedDenom(funds[i].denom) ? custodyOf[positionId] : address(0);
            if (wClone != address(0)) {
                IPositionCustody(wClone).pushOut(address(assetToken[funds[i].denom]), p.owner, funds[i].amount);
            } else {
                IERC20 token = assetToken[funds[i].denom];
                if (address(token) != address(0)) {
                    Tokenfactory.send(token, p.owner, funds[i].amount);
                }
            }
            // SELF-HEALING: the outbound transfer just SUCCEEDED, which
            // refutes any recorded freeze observation for this (position,
            // denom) — e.g. the issuer un-froze after a liquidation marked
            // it. Clearing only NARROWS blacklist-auctionability, and a
            // genuinely frozen denom can never reach this line (its transfer
            // reverts above), so no stronger gate is needed.
            if (observedFrozen[positionId][funds[i].denom]) {
                delete observedFrozen[positionId][funds[i].denom];
                emit CollateralFreezeCleared(positionId, funds[i].denom);
            }
            emit Withdraw(p.owner, positionId, funds[i].denom, funds[i].amount);
        }
        // [/STEP 3]

        // [STEP 3.5: custody reconciliation — demote below the floor.]
        // A withdrawal can drop a position under CUSTODY_VALUE_FLOOR; fold its
        // clone back into the shared pool and recycle it. A frozen clone is
        // left in place for the blacklist-auction path.
        _reconcileCustody(positionId, p);
        // [/STEP 3.5]

        // [STEP 4: refresh LTV from Collateral on remaining entries]
        _refreshLtvFromCollateral(p);
        // [/STEP 4]

        // [STEP 5: solvency check]
        // F2 (audit): the post-withdraw solvency check values ALL remaining
        // collateral, so EVERY collateral asset's price must be safe — not just
        // the withdrawn denoms gated in STEP 1. Otherwise a withdrawal could be
        // approved against a stale/unsafe price on a NON-withdrawn asset, and
        // when that price corrects the position is left undercollateralised.
        // Mirrors `increaseDebt`/`liquidate` (which already loop all collateral)
        // and the Rust source (`check_assets_not_frozen` over the whole position).
        for (uint256 i = 0; i < p.collateral_assets.length; ++i) {
            _requirePriceSafe(p.collateral_assets[i].asset_denom);
        }

        // Oracle prices are pulled fresh in `_resolvePrices`.
        // Q41-W1 (owner ruling 2026-09-20): gate on the BORROW line, Rust
        // `positions.rs:498-507` `insolvency_check(.., true)` — else a borrower
        // maxes out and withdraws to a higher LTV than they could borrow at.
        uint256[] memory prices = _resolvePrices(p);
        if (CdpInternal.insolvent(_loadMemPosition(p), prices, true)) {
            revert InsolventAfterAction();
        }
        // [/STEP 5]

        _assertCollateralRateAlignment();

        // [STEP 6: Invariant B — post-op per-position solvency (no-worse).]
        _assertPositionSolventPostOp(p, preDebt, preColl);
    }

    // -----------------------------------------------------------------
    // Action — IncreaseDebt (cdp.qnt:603-641)
    // -----------------------------------------------------------------

    /// @notice Mint additional CDT against the position. Audit C-3 / parity
    ///         C-5 — internal oracle, asset circuit-breaker per touched
    ///         collateral. All new debt is variable-rate.
    /// @dev    The 1/3/6-month fixed-rate borrowing feature was removed
    ///         2026-08-17 (PORT ADJUDICATION — see SOLIDITY_PORT_GUIDE.md).
    ///         Peg-debt borrowing (CDT->paired swap via the wired Transmuter)
    ///         is unaffected; use the 4-arg overload with `pegDebt=true`.
    function increaseDebt(uint256 positionId, bytes32 borrowAsset, uint256 amount)
        external
        nonReentrant
        notFrozen
    {
        _increaseDebt(positionId, borrowAsset, amount, false, address(0), 0);
    }

    /// @notice Peg-aware `increaseDebt`. `pegDebt=true` mints CDT to this
    ///         contract and swaps it to the paired asset via the wired
    ///         Transmuter (CDT->USDC), crediting the position OWNER; the debt
    ///         is booked in the peg pool (`peg_rate_segments`). `pegDebt=false`
    ///         is identical to the 3-arg variant.
    /// @dev    Peg path reverts `TransmuterNotWired` when no Transmuter is set
    ///         (Rust `positions.rs:1438-1442`).
    /// @custom:cite positions.rs:1413-1801 — increase_debt with peg_debt branch.
    /// @custom:cite rates.rs:433-447 — peg rates clone effective rates.
    function increaseDebt(
        uint256 positionId,
        bytes32 borrowAsset,
        uint256 amount,
        bool pegDebt
    ) external nonReentrant notFrozen {
        _increaseDebt(positionId, borrowAsset, amount, pegDebt, address(0), 0);
    }

    /// @notice Borrow and atomically route the fresh mint into one canonical
    ///         CuratorVault. Neither the caller nor the router receives carry
    ///         assets; the Transmuter output and retained CDT go directly to
    ///         `vault`, then the wired allocator records shares/AUM/binding.
    function increaseDebtAndCarry(
        uint256 positionId,
        bytes32 borrowAsset,
        uint256 amount,
        address vault
    ) external nonReentrant notFrozen returns (uint256 shares) {
        if (vault == address(0)) revert ZeroAddress();
        shares = _increaseDebt(positionId, borrowAsset, amount, false, vault, 0);
    }

    // -----------------------------------------------------------------
    // Fixed-rate hook (Q85 — PORT-ONLY; docs/Q85-FLOATING-DEBT-DESIGN.md §5)
    //
    // The smallest Cdp surface a floor-loan module needs on a frozen core.
    // NO module logic lives here: no auction, no term, no guarantor book.
    // Owner rulings: the Cdp gets the floor-loan hook and lender earnings on
    // fixed-rate debt are built into the Cdp before deploy (2026-11-12,
    // register G12 / G13); "guarantors don't pay the difference… if fixed is
    // ever under floating, it all goes to the normal revenue distributor; if
    // it's ever over, the excess goes to the guarantors" (2026-11-13).
    //
    // N12: both mutators are callable by `fixedRateModule` ONLY and fail
    // closed while it is unwired.
    // -----------------------------------------------------------------

    /// @notice Mint `amount` CDT against the position at a borrower rate
    ///         FIXED by the module. Same checks, caps and mint-to-OWNER as
    ///         `increaseDebt`; only the segment differs.
    /// @dev    The module must be an approved `positionOperator` of the
    ///         position owner (or the owner itself) — `_authorizedFor` inside
    ///         `_increaseDebt`. The fixed principal accrues the borrower
    ///         `fixedRate`, and is ALSO measured against the floating index
    ///         (`fixedRateGapOf`). The stress surcharge is not charged on it.
    function increaseDebtFixed(uint256 positionId, bytes32 borrowAsset, uint256 amount, uint256 fixedRate)
        external
        override
        nonReentrant
        notFrozen
    {
        if (msg.sender != fixedRateModule) revert NotFixedRateModule();
        if (fixedRate == 0 || fixedRate > MembraneConstants.MAX_INTEREST_RATE_BPS) {
            revert FixedRateOutOfBounds(fixedRate);
        }
        _increaseDebt(positionId, borrowAsset, amount, false, address(0), fixedRate);
        emit FixedRateDebtIncreased(positionId, amount, fixedRate);
    }

    /// @notice End the fixed term: accrue, then fold every fixed-rate segment
    ///         of the position into its floating segment. From this block the
    ///         principal pays the floating rate (register G18: a loan that
    ///         does not roll converts to a regular loan).
    /// @dev    Module-only and NOT conditional on the owner's operator
    ///         approval: the module's authority over debt it created must
    ///         outlive a revoked approval, or a borrower could keep an
    ///         expired fixed rate for ever. It moves no value: total debt is
    ///         unchanged, so there is no solvency or minimum-debt check.
    function convertFixedToVariable(uint256 positionId) external override nonReentrant notFrozen {
        if (msg.sender != fixedRateModule) revert NotFixedRateModule();
        StoredPosition storage p = _positions[positionId];
        if (!p.exists) revert PositionNotFound(positionId);
        _accruePosition(p);

        CdpInternal.RateSegment[] storage segments = p.rate_segments;
        uint256 n = segments.length;
        uint256 moved;
        uint256 kept;
        for (uint256 i = 0; i < n; ++i) {
            if (segments[i].fixedRate != 0) {
                moved += segments[i].amount;
            } else {
                if (kept != i) segments[kept] = segments[i];
                ++kept;
            }
        }
        for (uint256 i = n; i > kept; --i) {
            segments.pop();
        }
        if (moved > 0) _addPrincipal(segments, moved, 0);
        emit FixedRateConverted(positionId, moved);
    }

    /// @notice The fixed-versus-floating ledger of a position, as of its LAST
    ///         accrual (call `accrue(owner, [positionId])` first for a
    ///         current figure).
    /// @return fixedPrincipal  principal currently in fixed-rate segments
    /// @return fixedAccrued    cumulative interest the borrower accrued on
    ///                         fixed-rate principal
    /// @return floatingAccrued cumulative interest the same principal accrued
    ///                         against the floating index
    /// @return excessPaid      cumulative CDT sent to `fixedRateModule`
    /// @dev    Excess entitlement so far: `max(fixedAccrued − floatingAccrued, 0)`.
    ///         POOL SHORTFALL so far (floating above fixed — the open
    ///         consequence, board Q81): `max(floatingAccrued − fixedAccrued, 0)`.
    function fixedRateGapOf(uint256 positionId)
        external
        view
        override
        returns (uint256 fixedPrincipal, uint256 fixedAccrued, uint256 floatingAccrued, uint256 excessPaid)
    {
        CdpInternal.RateSegment[] storage segments = _positions[positionId].rate_segments;
        uint256 n = segments.length;
        for (uint256 i = 0; i < n; ++i) {
            if (segments[i].fixedRate != 0) fixedPrincipal += segments[i].amount;
        }
        FixedRateGap storage g = _fixedRateGap[positionId];
        return (fixedPrincipal, g.fixedAccrued, g.floatingAccrued, g.excessPaid);
    }

    /// @dev Q89 merge (2026-11-15): extracted verbatim from `_increaseDebt`
    ///      STEP 9 (curator line, fresh-mint carry) to keep that function under
    ///      the via-IR stack limit once `master`'s pre-op solvency pair shares
    ///      its frame. Behaviour is unchanged: the minted CDT is already held
    ///      by this contract when this runs.
    function _routeInitialCarry(StoredPosition storage p, uint256 positionId, address carryVault, uint256 amount)
        internal
        returns (uint256 carryShares)
    {
        uint256 coverageBefore = _positionCoverage(p);
        (uint256 retainedCdt, uint256 convertedCdt) =
            ICuratorAllocatorCoverage(curatorAllocator).previewInitialCarrySplit(carryVault, amount);
        if (retainedCdt > amount || convertedCdt != amount - retainedCdt) {
            revert InvalidCarrySplit(retainedCdt, convertedCdt, amount);
        }
        IERC20 cdt = IERC20(address(debtContract.cdt()));
        uint256 pairedAssets;
        if (convertedCdt != 0) {
            cdt.approve(address(transmuterForPeg), 0);
            cdt.approve(address(transmuterForPeg), convertedCdt);
            pairedAssets = ITransmuterCarryDraw(address(transmuterForPeg))
                .drawCarryForVault(carryVault, convertedCdt);
            cdt.approve(address(transmuterForPeg), 0);
        }
        if (retainedCdt != 0) Tokenfactory.send(cdt, carryVault, retainedCdt);
        carryShares = ICuratorAllocatorCoverage(curatorAllocator).finalizeInitialCarryAllocation(
            positionId, p.owner, carryVault, pairedAssets, retainedCdt, amount
        );

        // The new principal was borrowed and deployed in one frame, so
        // it is eligible for zero interest from this borrow boundary.
        // Add only the newly measured coverage; never retroactively
        // grant old undeployed debt the free interval.
        uint256 coverageAfter = _positionCoverage(p);
        uint256 addedCoverage = coverageAfter > coverageBefore ? coverageAfter - coverageBefore : 0;
        if (addedCoverage > amount) addedCoverage = amount;
        uint256 nextCovered = p.coveredAtLastAccrual + addedCoverage;
        p.coveredAtLastAccrual = nextCovered < coverageAfter ? nextCovered : coverageAfter;
        emit InitialCarryAllocated(
            p.owner,
            positionId,
            carryVault,
            amount,
            convertedCdt,
            retainedCdt,
            pairedAssets,
            carryShares
        );
    }

    /// @notice Shared implementation for the `increaseDebt` overloads and the
    ///         fixed-rate hook. `fixedRate == 0` is a floating draw.
    function _increaseDebt(
        uint256 positionId,
        bytes32 borrowAsset,
        uint256 amount,
        bool pegDebt,
        address carryVault,
        uint256 fixedRate
    ) internal returns (uint256 carryShares) {
        if (amount == 0) revert ZeroAmount();
        StoredPosition storage p = _positions[positionId];
        // PORT-ONLY periphery-enablement (position operators): owner OR an
        // approved operator may borrow; CDT (or transmuted USDC on the peg
        // path) is routed to the OWNER below (never the operator). No Rust
        // counterpart; excluded from parity audits. Owner-approved 2026-07-06.
        if (!p.exists || !_authorizedFor(p.owner)) revert PositionNotFound(positionId);

        // [STEP 0.5: REFRESH the stored line, then take the PRE-op reading.]
        // Owner approval 2026-09-22 (Invariant B no-worse rule). Minting debt
        // worsens the ratio by construction, so this caller's behaviour is
        // UNCHANGED — the assert still refuses any under-collateralized
        // result. This is the caller Invariant B was written for; the no-worse
        // rule does not loosen it.
        //
        // REFUTER M-1: this used to be a bare `_pokeLtvGlides`, which cranked
        // the registry but left the position's STORED `max_LTV` alone. The
        // STEP 7 `CdpInternal.insolvent` gate reads that stored line while the
        // post-op assert re-derives from the LIVE one — so a borrow could be
        // admitted against a stale-high stored line and then rejected (or, in
        // the other direction, refused against a stale-low one) by an assert
        // reading a different number. `_refreshLtvFromCollateral` pokes AND
        // writes, so every gate in this function sees one line.
        _refreshLtvFromCollateral(p);
        (uint256 preDebt, uint256 preColl) = _solvencyPair(p);
        // [/STEP 0.5]

        // [STEP 1: peg path requires a wired Transmuter (Rust:1438-1442).]
        if ((pegDebt || carryVault != address(0)) && address(transmuterForPeg) == address(0)) {
            revert TransmuterNotWired();
        }
        if (carryVault != address(0) && curatorAllocator == address(0)) revert CuratorAllocatorNotWired();

        // [STEP 2: enforce per-position single-borrow-asset]
        // The simplified port stores `borrowAsset` on the position so
        // closePosition can decrement the right per-asset ledger (M-7).
        if (p.borrowAsset == bytes32(0)) {
            p.borrowAsset = borrowAsset;
        } else if (p.borrowAsset != borrowAsset) {
            revert WrongBorrowAsset(p.borrowAsset, borrowAsset);
        }
        // R73 (Q82): the name must be collateral this position holds. The
        // STEP 3 cap and the per-asset ledgers in STEP 8 follow the name, so
        // a name the position does not hold put debt on a stranger's ledger
        // and skipped the cap of the collateral that backs it.
        {
            uint256 heldIdx = _findStoredCassetIdx(p, borrowAsset);
            if (heldIdx == type(uint256).max || p.collateral_assets[heldIdx].asset_amount == 0) {
                revert BorrowAssetNotHeld(positionId, borrowAsset);
            }
        }
        // [/STEP 2]

        // [STEP 3: §3 borrow cap during onboarding window]
        if (address(collateral) != address(0)) {
            collateral.requireBorrowAllowed(
                borrowAsset,
                totalBorrowedAgainstAsset[borrowAsset],
                amount,
                _lentIntoTranche(borrowAsset)
            );
        }
        // [/STEP 3]

        // [STEP 4: parity C-5 — circuit-breaker on every position asset]
        // Mirror Rust `check_assets_not_frozen` in `positions.rs:1456-1462`.
        for (uint256 i = 0; i < p.collateral_assets.length; ++i) {
            _requirePriceSafe(p.collateral_assets[i].asset_denom);
        }
        // [/STEP 4]

        // [STEP 5: refresh the floating rate, then accrue, before the debt
        //          is added]
        // Rust `positions.rs:1465`: `accrue(position)` first. The refresh is
        // STRICT on this path only: a wired avoidance-rate source that cannot
        // be read reverts the borrow (the pre-Q85 behaviour of a draw), so a
        // broken source stays visible. Every other accrual holds the rate.
        _accruePositionAt(p, _refreshAdaptiveRate(true));
        // Points hook — same pre-mutation insertion as the 3-arg overload.
        _notifyPoints(p, positionId, CdpInternal.totalPositionDebt(_loadMemPosition(p)));
        // [/STEP 5]

        // [STEP 6: add the principal to the pool's FLOATING segment.]
        // REMEDIATION (Q85 / R58, owner 2026-11-13: "All debt is supposed to
        // float except fixed rates; the rate smoothing was the added
        // predictability"). This step used to store
        // `_positionEffectiveRate(p)` in the segment, and accrual charged
        // that draw-day rate for the life of the loan. Floating principal now
        // carries NO rate: it accrues from the cumulative `rateIndex`
        // (`_accruePositionAt`), as Rust's variable segment does
        // (`RateSegment.fixed_rate == None`, types.rs:534-537; index ratio
        // rates.rs:806-838). Peg and regular debt share the index
        // (acquisition bump retired — HP-22).
        //
        // Floating debt is ONE segment per pool whatever the rate history, so
        // rate churn can no longer grow a position toward
        // MAX_RATE_SEGMENTS_PER_POSITION (H2 / Major-M-8 stay closed: the
        // O(segments) walks see one floating segment).
        // Regression: test/regression/R58FloatingDebt.t.sol.
        //
        // Q85 fixed-rate hook: `fixedRate != 0` (module-only, regular pool
        // only) adds to the segment that already holds that rate, or pushes
        // one, bounded by MAX_RATE_SEGMENTS_PER_POSITION.
        _addPrincipal(pegDebt ? p.peg_rate_segments : p.rate_segments, amount, fixedRate);
        // [/STEP 6]

        // [STEP 7: solvency + debt-minimum]
        // Q41-W1 (owner ruling 2026-09-20): gate on the BORROW line
        // (avg max_borrow_LTV), Rust `positions.rs:1700-1708`
        // `insolvency_check(.., true)`. Liquidation stays on max_LTV.
        uint256[] memory prices = _resolvePrices(p);
        if (CdpInternal.insolvent(_loadMemPosition(p), prices, true)) {
            revert InsolventAfterAction();
        }
        uint256 totalDebt = CdpInternal.totalPositionDebt(_loadMemPosition(p));
        if (totalDebt < debtMinimum) revert DebtBelowMinimum(totalDebt);
        // [/STEP 7]

        // [STEP 8: book the new debt]
        // T3: no `creditMinted +=` here — `debtContract.mintBorrow` (below) is
        // the sole writer of the aggregate counter (`cdt_minted`); double-write removed.
        totalBorrowedAgainstAsset[borrowAsset] += amount;
        if (supplyCapIndex[borrowAsset] != 0) {
            supplyCaps[supplyCapIndex[borrowAsset] - 1].debt_total += amount;
        }
        // [/STEP 8]

        // [STEP 9: mint CDT. Non-peg mints straight to the OWNER. Peg mints to
        //          this contract, then the Transmuter swaps CDT->paired and
        //          forwards it to the OWNER. CEI: all state writes above;
        //          external calls (mint + transmute) here; nonReentrant guards
        //          re-entry.]
        if (address(debtContract) != address(0)) {
            // PORT-ONLY periphery-enablement (position operators): the final
            // recipient is the position OWNER, not msg.sender. Behavior-
            // identical for direct owners (msg.sender == p.owner); for operator
            // calls it routes funds straight to the owner so an operator never
            // custodies them. No Rust counterpart; excluded from parity audits.
            // Owner-approved 2026-07-06.
            address mintTo = (pegDebt || carryVault != address(0)) ? address(this) : p.owner;
            debtContract.mintBorrow(mintTo, amount);
            if (carryVault != address(0)) {
                // Q89 merge: the carry branch (curator line) lives in
                // `_routeInitialCarry`. Inline, it shared a frame with
                // `master`'s pre-op solvency pair (STEP 0.5) and the via-IR
                // stack overflowed by one slot. Body moved verbatim.
                carryShares = _routeInitialCarry(p, positionId, carryVault, amount);
            } else if (pegDebt) {
                // Approve the Transmuter to pull our freshly-minted CDT.
                IERC20 cdt = IERC20(address(debtContract.cdt()));
                // Reset-then-set to play nicely with USDT-style ERC20s.
                cdt.approve(address(transmuterForPeg), 0);
                cdt.approve(address(transmuterForPeg), amount);
                transmuterForPeg.transmute(true, amount, p.owner);
            }
        }
        // [/STEP 9]

        emit DebtIncreased(p.owner, positionId, borrowAsset, amount);

        // [STEP 10: Invariant B — post-op per-position solvency (no-worse).]
        _assertPositionSolventPostOp(p, preDebt, preColl);
    }

    // -----------------------------------------------------------------
    // Action — Repay (cdp.qnt:689-725)
    // -----------------------------------------------------------------

    /// @notice Repay `amount` against `(positionOwner, positionId)`.
    ///
    /// @dev    FLOW:
    ///         1. Validate amount and position.
    ///         2. Accrue interest first so the LIFO drain hits up-to-date
    ///            principal + interest.
    ///         3. PULL CDT via Tokenfactory.burn — audit C-1 fix.
    ///         4. Drain `pending_interest` then rate-segments LIFO.
    ///         5. Decrement `creditMinted`, per-asset borrow totals,
    ///            supply-cap debt counters.
    ///         6. Refund over-payment (parity M-6).
    ///         7. Enforce `debtMinimum` post-decrement (audit M-5).
    ///
    /// @dev    Parity C-2 — `notFrozen` was missing previously.
    /// @dev    R73: the fourth argument (a borrow-asset name) is kept for ABI
    ///         stability and is NOT read. The ledgers follow the position's
    ///         stored borrow asset (STEP 4).
    function repay(uint256 positionId, address positionOwner, uint256 amount, bytes32 /* borrowAsset */ )
        external
        nonReentrant
        notFrozen
    {
        if (amount == 0) revert ZeroAmount();
        StoredPosition storage p = _positions[positionId];
        if (!p.exists || p.owner != positionOwner) revert PositionNotFound(positionId);

        // [STEP 1: accrue then snapshot]
        _accruePosition(p);

        // [STEP 1.1: pin the LTV line, then take the PRE-op reading.]
        // Owner approval 2026-09-22, closing parity-audit §3 row 5b: this is
        // THE call the old absolute assert bricked. After a live LTV drop a
        // position above the new line could not partial-repay — the one action
        // that cures it — because the assert refused any result above the
        // line, regardless of direction. A repay strictly lowers the ratio, so
        // under the no-worse rule it now always passes. (A 100% repay already
        // short-circuits: `debtValueUSD == 0` returns early.)
        // ORDER IS LOAD-BEARING: the reading is taken AFTER `_accruePosition`.
        // Interest that accrued before the user showed up is not something
        // their repayment did; charging it to them here would re-create the
        // brick for any position whose accrued interest exceeds the repayment.
        //
        // NO POKE HERE (refuter M-1). `currentMaxLTV` is a pure function of
        // storage and `block.timestamp`, and NOTHING between this reading and
        // the STEP 6 assert pokes the glide — `repay` never refreshes the
        // stored line. So both readings see the same line whether or not the
        // registry is cranked, and the poke was pure crank duty paid on the
        // repay path for no correctness gain. `pokeLtv` is permissionless;
        // cranking is somebody else's job.
        (uint256 preDebt, uint256 preColl) = _solvencyPair(p);
        // [/STEP 1.1]

        uint256 currentDebt = CdpInternal.totalPositionDebt(_loadMemPosition(p));
        // Points hook — Rust `check_volatile_window_and_update` at
        // `positions.rs:701`: after accrue, BEFORE this repay's own debt
        // change, so the window snapshot cannot include this action.
        _notifyPoints(p, positionId, currentDebt);
        // H3: snapshot the position's per-duration fixed totals AFTER accrual
        // (which already released caps for any naturally-expired segments) so we
        // can release the caps for whatever this repay pops early.

        // Parity M-6 — Rust `positions.rs:898-916` refunds excess instead
        // of reverting. We follow the same UX: clamp `amount` to debt.
        uint256 effectiveAmount = amount > currentDebt ? currentDebt : amount;
        uint256 excess = amount - effectiveAmount;
        if (effectiveAmount == 0) revert AmountAboveDebt(amount, currentDebt);
        // [/STEP 1]

        // [STEP 2: pull CDT, split the payment interest-first, then burn the
        //          principal and COLLECT the interest as real revenue]
        // Audit C-1 fix. The caller sends `amount` (including excess); we
        // consume `effectiveAmount` of it and refund the surplus.
        //
        // The split is computed exactly ONCE here — STEP 3's LIFO drain
        // reuses `interestPaid` / `principalPortion` rather than recomputing
        // the same min(), so the burn, the revenue collection, and the ledger
        // decrements can never disagree.
        //
        // Rust ref: `credit_burn_rev_msg` (positions.rs:3683-3812) splits the
        // repayment the same way — the interest slice becomes revenue, the
        // principal slice is burned against the credit asset.
        IERC20 cdt = address(debtContract) != address(0)
            ? IERC20(address(debtContract.cdt()))
            : IERC20(address(0));
        uint256 interestPaid = p.pending_interest >= effectiveAmount ? effectiveAmount : p.pending_interest;
        uint256 principalPortion = effectiveAmount - interestPaid;
        if (address(cdt) != address(0)) {
            // Pull the full amount first to keep CEI clean — burns, the
            // revenue forward, and the refund all happen after the inbound
            // transfer settles.
            Tokenfactory.pull(cdt, msg.sender, address(this), amount);
            // Principal is destroyed: it is the CDT the Debt organ minted.
            if (principalPortion > 0) {
                Tokenfactory.burn(cdt, address(this), principalPortion);
            }
            // NOTE: the interest slice is NOT routed here. It is protocol
            // income and gets forwarded in STEP 3.5, AFTER the position state
            // is drained — see the CEI note there.
            if (excess > 0) {
                Tokenfactory.send(cdt, msg.sender, excess);
            }
        }
        // [/STEP 2]

        // [STEP 3: LIFO drain — pending_interest first, then segments]
        // `interestPaid` / `principalPortion` were fixed in STEP 2 against the
        // same `p.pending_interest` value; reuse them verbatim so the drain
        // and the revenue collection stay in lockstep (no double-count).
        p.pending_interest -= interestPaid;
        uint256 remaining = principalPortion;
        // H1: the system debt ledgers (creditMinted / totalBorrowedAgainstAsset /
        // debt_total) track PRINCIPAL only — they are incremented by principal at
        // borrow and never by accrued interest. `remaining` here (after draining
        // pending_interest) is exactly the principal portion of this repayment;
        // decrementing the ledgers by the interest-inclusive `effectiveAmount`
        // would drift them below true outstanding principal and free phantom
        // borrow-cap headroom.
        uint256 principalPaid = remaining;
        for (uint256 i = p.rate_segments.length; i > 0 && remaining > 0; --i) {
            CdpInternal.RateSegment storage seg = p.rate_segments[i - 1];
            if (seg.amount >= remaining) {
                seg.amount -= remaining;
                remaining = 0;
                if (seg.amount == 0) p.rate_segments.pop();
            } else {
                remaining -= seg.amount;
                p.rate_segments.pop();
            }
        }
        // Peg-debt fix: drain any leftover into peg_rate_segments (Rust default
        // order — regular pool first, then peg pool; debt_manager.rs
        // repay_segments_default_order). Without this, peg debt is minted but
        // NEVER repaid — totalPositionDebt counts it forever and a pure-peg
        // position can't be repaid or fully closed.
        for (uint256 i = p.peg_rate_segments.length; i > 0 && remaining > 0; --i) {
            CdpInternal.RateSegment storage pseg = p.peg_rate_segments[i - 1];
            if (pseg.amount >= remaining) {
                pseg.amount -= remaining;
                remaining = 0;
                if (pseg.amount == 0) p.peg_rate_segments.pop();
            } else {
                remaining -= pseg.amount;
                p.peg_rate_segments.pop();
            }
        }
        // H3: release the fixed-rate caps for the fixed segments this repay
        // popped early (before their natural expiry).
        // [/STEP 3]

        // [STEP 3.5: forward the interest slice as revenue]
        // CEI: this is the LAST external call that touches another organ, and
        // it runs only after every mutation to `p` above has settled — so a
        // re-entrant view of this position sees fully-drained state, not a
        // half-repaid one. `repay` is `nonReentrant` besides, but the ordering
        // means correctness does not depend on that guard alone.
        //
        // Interest is NOT destroyed (unless revenue distribution is off): it
        // is protocol income forwarded to the RevenueDistributor as real CDT.
        // This replaces the deleted `Debt.takeRevenue()` mint — Rust never
        // mints for revenue (cdp/src/contract.rs:441-452).
        if (interestPaid > 0 && address(cdt) != address(0)) {
            _collectInterestRevenue(p, cdt, interestPaid);
        }
        // [/STEP 3.5]

        // [STEP 4: cross-organ bookkeeping]
        // R73 (Q82): the ledgers follow the position's STORED borrow asset,
        // the key `_increaseDebt` booked the debt under and every liquidation
        // path already reduces (`_reduceDebtLedgers(p.borrowAsset, ..)`). The
        // `borrowAsset` argument is not read: a caller-named key let a
        // repayment leave the debt on its real ledger and reduce another.
        _reduceDebtLedgers(p.borrowAsset, principalPaid);
        // [/STEP 4]

        // [STEP 5: debtMinimum post-decrement (audit M-5)]
        uint256 remainingDebt = CdpInternal.totalPositionDebt(_loadMemPosition(p));
        if (remainingDebt > 0 && remainingDebt < debtMinimum) {
            revert DebtBelowMinimum(remainingDebt);
        }
        // [/STEP 5]

        emit Repaid(positionOwner, positionId, effectiveAmount);

        // [STEP 6: Invariant B — post-op per-position solvency (no-worse).]
        _assertPositionSolventPostOp(p, preDebt, preColl);
    }

    // -----------------------------------------------------------------
    // Action — Liquidate (cdp.qnt:727-772)
    // -----------------------------------------------------------------

    /// @notice Liquidate an insolvent position via LiquidationEngine.
    ///
    /// @dev    FLOW:
    ///         1. Gate: 1-hour post-unfreeze grace (parity C-4).
    ///         2. Solvency check using internal oracle prices.
    ///         3. Per-asset price-safety check (parity C-5).
    ///         4. Set propagation, call engine.
    ///         5. Update ring-buffered stats counter (parity M-9).
    ///         6. Run rate-assurance.
    function liquidate(uint256 positionId, address positionOwner)
        external
        nonReentrant
        notFrozen
    {
        StoredPosition storage p = _positions[positionId];
        if (!p.exists || p.owner != positionOwner) revert PositionNotFound(positionId);

        // [STEP 1: post-unfreeze grace gate]
        // Rust `liquidations.rs:73-82` — 1-hour window after unfreeze.
        uint256 endTime = freezeTimer.endTime;
        if (endTime != 0) {
            uint256 graceEnds = endTime + POST_FREEZE_LIQUIDATION_GRACE_S;
            if (block.timestamp < graceEnds) {
                revert LiquidationGraceActive(block.timestamp, graceEnds);
            }
        }
        // [/STEP 1]

        // [STEP 2: accrue]
        _accruePosition(p);

        // [STEP 2.3: refresh the liquidation line BEFORE gating on it.]
        // OWNER RULING 2026-09-22 (LTV change cap) + parity-audit row 5, which
        // this closes: master gated `liquidate` on the STORED `CAsset.max_LTV`
        // snapshot, refreshed only by `deposit`/`withdraw`. Both directions of
        // that staleness move real value (CAPITAL_LOSS_SURFACE COL-G2) — a
        // stale HIGH line let an insolvent position dodge liquidation until
        // someone touched it (bad debt the protocol eats), and a stale LOW line
        // liquidated a SOLVENT borrower on a line the protocol no longer
        // applied. Refreshing here means the gate below, the engine's
        // `avgMaxLtv` (read from these same stored fields) and the post-op
        // asserts all see ONE line.
        // Safe on the hot path because of the glide itself: the refresh can
        // only move the line by at most one window's 5 pp, and `pokeLtv` writes
        // nothing when the asset is stable.
        _refreshLtvFromCollateral(p);
        // [/STEP 2.3]

        // [STEP 2.5: USDC-isolation freeze awareness (net-new)]
        // A blacklisted USDC custody clone cannot be seized. We value it at 0 for
        // the solvency gate, and the engine ALSO prices it 0 in
        // `positionCollateral` — so the standard cascade liquidates the SEIZABLE
        // (non-frozen) collateral and leaves the frozen USDC untouched (reported
        // at full amount in `remainingAmounts`). The frozen position is then left
        // OPEN holding [frozen USDC + residual debt], which the blacklist auction
        // resolves next; this is the "regular liquidation FIRST, then auction,
        // then bad debt" pipeline, handled entirely by the normal path below
        // (no custom branch — keeps one liquidation code path consistent with the
        // real engine). If the non-frozen collateral already covers the debt
        // (solvent at 0), the protocol isn't at risk and the position is NOT
        // liquidatable.
        (bool frozen,) = _frozenCollateralIdx(positionId);
        // [/STEP 2.5]

        // [STEP 2b: solvency check — frozen USDC valued at 0 when present]
        // PORT-ONLY relaxation (owner session 2026-08-14): a SOLVENT position
        // with an ARMED delay timer falls through to the engine instead of
        // reverting — the engine's SavedByDelay branch clears the stale timer
        // (timer-only lane: nothing seized, STEP 6 assert skipped). Without
        // this, the timer is unreachable-stale after recovery and silently
        // converts the NEXT band entry into an instant DelayExpired seizure.
        // Rust shares the bare-revert gate (liquidations.rs:128-130) and
        // strands the timer the same way — divergence-with-justification.
        uint256[] memory prices = frozen ? _liquidationPrices(p, positionId) : _resolvePrices(p);
        // Pre-liquidation debt + collateral value, for the STEP 6 monotone
        // check ("a liquidation must not RAISE the position's LTV").
        uint256 debtPre;
        uint256 cvPre;
        {
            CdpInternal.Position memory mp = _loadMemPosition(p);
            debtPre = CdpInternal.totalPositionDebt(mp);
            cvPre = CdpInternal.collateralValue(mp, prices);
        }
        if (!CdpInternal.insolvent(_loadMemPosition(p), prices)) {
            if (
                address(liquidationEngine) != address(0)
                    && liquidationEngine.hasArmedTimer(positionOwner, positionId)
            ) {
                // Recovered position, stale timer: clear it via the engine's
                // dedicated SavedByDelay entry (no accrual, no venue recall,
                // no cascade — bookkeeping only) and return. Deliberately NOT
                // the full engine.liquidate: its Step 1.5 venue recall would
                // persist against a healthy position here (in Rust the reply
                // error rolls it back; the synchronous port would not).
                liquidationEngine.clearRecoveredTimer(positionId, positionOwner);
                return;
            }
            revert InsolventAfterAction();
        }
        // [/STEP 2]

        // [STEP 3: per-asset price-safety (parity C-5)]
        for (uint256 i = 0; i < p.collateral_assets.length; ++i) {
            _requirePriceSafe(p.collateral_assets[i].asset_denom);
        }
        // [/STEP 3]

        // [STEP 4: call engine]
        // Min-2 (FIXED): forward the real liquidator (`msg.sender`) to the
        // engine via the 3-arg `liquidate`, so the keeper/caller fee routes to
        // the actual liquidator and not to this CDP (which the engine would
        // otherwise see as `msg.sender`).
        // PROPOSAL D2 (gas): the `repayPropagation` mirror that used to be
        // staged here is removed — write-only state, five slots per call.

        // Timer-only lane flag — must survive to STEP 6, where the post-op
        // solvency assert is skipped: an in-band position is DELIBERATELY left
        // above maxLtv under the delay timer's protection.
        bool timerOnlyLane = false;
        if (address(liquidationEngine) != address(0)) {
            // Reset the venue-recall accumulator before the engine runs Step 1.5
            // (which calls back into `applyVenueRecall`).
            _recalledDebtThisLiq = 0;
            // Q89 merge: expose the active target to `recordPendingBadDebt`
            // (curator line, bad-debt recovery cap) for the duration of the
            // synchronous engine call only. Transient, cleared right after.
            _liqActivePositionId = positionId;
            _liqActive = true;
            liquidationEngine.liquidate(positionId, positionOwner, msg.sender);
            _liqActive = false;

            // [STEP 4.4: MID-CASCADE FREEZE RE-READ.
            //  `frozen` was snapshotted at STEP 2.5 BEFORE the engine ran, so
            //  it cannot see a freeze the engine only just discovered at the
            //  seizure transfer itself (the unknown-freeze-ABI case, which is
            //  the entire reason `observedFrozen` exists). Every consumer of
            //  `frozen` below is downstream of the engine, so all three read a
            //  stale `false` without this refresh:
            //    :fully  -> `_closePositionFully` WIPES the position's
            //               collateral accounting and sets exists = false,
            //               orphaning a clone that still physically holds the
            //               frozen funds and leaving `quoteFrozenAuction` with
            //               an empty collateral list — the lot becomes
            //               unauctionable forever.
            //    :!settled fallback -> same wipe on the legacy/mock path.
            //    :STEP 6 -> `_assertPositionSolventPostOp` values the frozen
            //               entry at LIVE oracle price (it ignores
            //               `observedFrozen`), so a frozen-heavy position left
            //               above maxLtv reverts the whole tx and ROLLS BACK
            //               the `observedFrozen` write that was just earned.
            //  Only ever promotes false -> true; a position frozen at entry
            //  stays frozen.]
            if (!frozen) (frozen,) = _frozenCollateralIdx(positionId);
            // [/STEP 4.4]

            // [STEP 4.5: F1 — settle from the engine's reported result.
            //  The engine ran the cascade and stashed (debtRepaid, the
            //  REMAINING per-asset collateral, and whether the collateral was
            //  exhausted). We REDUCE the position by what was actually
            //  seized/repaid and keep it OPEN on a true partial liquidation;
            //  we FULLY CLOSE (letting the bad-debt waterfall stand) only when
            //  the engine reports the collateral exhausted. A mock/legacy
            //  engine that exposes no result (valid==false or no getter) falls
            //  back to the pre-F1 full close, so existing wiring is unaffected.
            //  Reading the result AFTER the synchronous call avoids a reentrant
            //  callback into this nonReentrant frame.]
            bool settled = false;
            try ILiquidationEngineResult(address(liquidationEngine)).lastLiquidationResult()
                returns (
                    uint256 rPid,
                    address rOwner,
                    uint256 rRepaid,
                    bool fully,
                    bool valid,
                    bool timerOnly,
                    bytes32[] memory remDenoms,
                    uint256[] memory remAmounts
                )
            {
                if (valid && rPid == positionId && rOwner == positionOwner) {
                    if (timerOnly) {
                        // Timer-only / SavedByDelay: the engine armed or cleared
                        // the delay timer and seized NOTHING. The position must
                        // be left exactly as-is — settling here (or falling to
                        // the legacy full close below) wiped in-band positions
                        // before this lane existed (sensory D-run 2026-08-14).
                        timerOnlyLane = true;
                    } else if (fully && !frozen) {
                        // A FROZEN position is NEVER fully closed: the frozen
                        // USDC physically remains (priced 0 to the engine, so it
                        // sits in `remainingAmounts` at full amount) and must be
                        // preserved for the blacklist auction.
                        // Full close ignores `rRepaid` (retires the remaining
                        // post-recall principal), so no venue-recall netting needed.
                        _closePositionFully(p, positionId);
                    } else {
                        // Net out the venue-recall portion already drained+retired
                        // by `applyVenueRecall`, so the partial settlement only
                        // handles the cascade (LiqQueue/sell-wall) repayment.
                        uint256 cascadeRepaid =
                            rRepaid > _recalledDebtThisLiq ? rRepaid - _recalledDebtThisLiq : 0;
                        _applyPartialLiquidation(p, positionId, cascadeRepaid, remDenoms, remAmounts);
                    }
                    settled = true;
                }
            } catch {}

            // Legacy/mock fallback full-close — but never for a frozen position
            // (would wipe + orphan the frozen USDC clone), and never on the
            // timer-only lane (position untouched by design).
            if (!settled && !frozen) {
                _closePositionFully(p, positionId);
            }
            // [/STEP 4.5]
        }
        // [/STEP 4]

        // [STEP 5: ring-buffered counter (parity M-9 — rolls instead of
        // freezing)]
        unchecked {
            liquidationStatsLength = liquidationStatLimit == 0
                ? liquidationStatsLength + 1
                : (liquidationStatsLength + 1) % (liquidationStatLimit + 1);
        }
        // [/STEP 5]

        emit PositionLiquidated(positionOwner, positionId);
        // PROPOSAL D2 (gas): `repayPropagation.active = false` removed with the
        // struct — the cascade is synchronous, so the flag was never observable
        // as `true` by anything outside this call frame.

        _assertCollateralRateAlignment();

        // [STEP 6: post-liquidation check — LTV MUST NOT INCREASE (owner-ruled
        //         2026-09-17; replaces Invariant B's full-solvency assert ON THIS
        //         PATH ONLY — every borrower-driven op still runs
        //         `_assertPositionSolventPostOp`).
        //         WHY: liquidation is the one op whose INPUT is an insolvent
        //         position. Demanding a full cure in one tx turned partial
        //         progress into NO progress — thin LiqQueue depth, a price tick,
        //         or a fee leg tipping a just-cured position back over the line
        //         reverted the whole call, discarding the repayment AND any
        //         completed venue recall. The barrier that matters here is
        //         monotonicity: whatever the engine reports, the position must
        //         not leave WORSE than it arrived (attacker direction: a keeper
        //         / faulty engine wants MORE collateral out per unit of debt
        //         repaid — that is exactly an LTV increase).
        //         Cross-multiplied so an emptied collateral side cannot divide
        //         by zero: debtPost/cvPost <= debtPre/cvPre.
        //         Skips unchanged: position wiped by a full close (`exists =
        //         false`), FROZEN (residual debt backed by not-yet-liquidatable
        //         USDC pending the blacklist auction; priced 0 pre, live post),
        //         and the timer-only lane (position untouched by design).]
        //         Q68 (R55), carried by the Q89 merge: ALSO skip when the engine
        //         armed a timer in this call. After a real cascade that is only
        //         the CONTINUATION timer of a work-capped call: the queue repaid
        //         part of the target and the next call resumes.
        //
        //         Q94 — OWNER RULING 2026-11-19 (board Q89 decision D1, option
        //         B): "B, can't have liquidations waiting for better bids."
        //         A liquidation MAY raise the LTV when the fill comes from the
        //         liquidation queue. The queue is pay-as-bid with no bound on
        //         the premium (owner 2026-11-12), so a fill at a premium above
        //         1 - LTV raises the LTV. Before this ruling such a call
        //         reverted here unless the engine armed a continuation timer,
        //         and it reverted the same way on every retry.
        //         WHAT IS NOT JUDGED: the queue's fill, and the caller fee of a
        //         call that the queue filled.
        //         WHAT IS STILL JUDGED: the sell wall. In a call with a queue
        //         fill the wall's own leg must not sell collateral for less
        //         CDT than the position's LTV at the start of the call:
        //         wallRepaid / wallSoldValue >= debtPre / cvPre. That is the
        //         same line the whole-call check draws for a wall-only call, so
        //         a keeper cannot post one small bid to get an unchecked
        //         sandwich of the wall. A call with NO queue fill is checked
        //         exactly as before (whole call, fee included).
        //         The engine is asked for the fills only when the whole-call
        //         check has failed, so the usual liquidation pays no gas for it.
        //         WHAT BOUNDS THE RISE: only the queue's own premium grid
        //         (`LiqQueue.MAX_PREMIUM`, 50 %) and the collateral that is on
        //         the position. No rule stops a queue fill at 100 % LTV.
        if (
            p.exists && !frozen && !timerOnlyLane
                && !(
                    address(liquidationEngine) != address(0)
                        && liquidationEngine.hasArmedTimer(positionOwner, positionId)
                )
        ) {
            CdpInternal.Position memory mpPost = _loadMemPosition(p);
            uint256 debtPost = CdpInternal.totalPositionDebt(mpPost);
            if (debtPost * cvPre > debtPre * CdpInternal.collateralValue(mpPost, _resolvePrices(p))) {
                (uint256 queueRepaid, uint256 wallRepaid, uint256 wallSoldValue) =
                    liquidationEngine.lastLiquidationFills();
                if (queueRepaid == 0 || wallRepaid * cvPre < debtPre * wallSoldValue) {
                    revert LiquidationRaisedLtv(positionId);
                }
            }
        }

        // [STEP 7: AUTO-HANDOFF to the blacklist auction (owner ruling
        //  2026-08-27).] The cascade has done all it can; whatever is frozen is
        //  still sitting in the position. Open the auction NOW, in the same
        //  transaction that discovered the freeze.
        //
        //  WHY NOT LEAVE IT PERMISSIONLESS-ONLY: `startBlacklistAuction` had no
        //  deadline and no incentive, and nothing in the codebase called it.
        //  Worse, the keeper who would have to call it earns NOTHING on an
        //  all-frozen position — collateral value is 0, so the gas-indexed
        //  stipend caps to 0 in `_applyFeeCap`. Bots chase profitable work, so
        //  a fee-less second call is a step that never happens (the same
        //  reasoning that retired the `hasGoneThroughUSDCAuction` flag in
        //  `5ff6517`; the fix there was to make the flow SHORTER, which is what
        //  folding the start into `liquidate` does).
        //
        //  TRY/CATCH IS LOAD-BEARING: `liquidate` must never revert because the
        //  auction organ is unwired, mid-upgrade, or already holds a live
        //  auction for this position. A failure here costs the auction one
        //  block, not the liquidation. The permissionless entrypoint stays as
        //  the retry path.
        //  CODE-SIZE CHECK IS PART OF THE TRY/CATCH, not a redundant nicety:
        //  Solidity emits an `extcodesize` guard BEFORE a high-level external
        //  call, and that guard reverts in THIS frame — `catch` never sees it.
        //  So a non-contract `auctionContract` (an EOA, an unwired stub, a
        //  test harness placeholder) would bring down the whole liquidation
        //  despite the try/catch. `!= address(0)` does not cover it.
        if (frozen && p.exists && auctionContract.code.length != 0) {
            try IBlacklistAuctionStarter(auctionContract).startBlacklistAuction(positionId) {}
            catch {}
        }
        // [/STEP 7]
    }

    /// @notice F1 — full close of a liquidated position (collateral exhausted, or
    ///         legacy/mock-engine fallback). Zeroes debt + collateral, decrements
    ///         every ledger by the FULL stored amount, and marks the position
    ///         non-existent so it cannot be replay-liquidated. This is the pre-F1
    ///         STEP 4.5 behavior, now reached only when the engine reports the
    ///         position fully liquidated (or exposes no result).
    function _closePositionFully(StoredPosition storage p, uint256 positionId) internal {
        bytes32 borrowAssetCached = p.borrowAsset;
        uint256 prevDebt = CdpInternal.totalPositionDebt(_loadMemPosition(p));
        // H1: the ledgers track principal only. Subtract the interest portion so
        // the decrement matches how creditMinted etc. were incremented at borrow.
        uint256 principalPortion = prevDebt > p.pending_interest ? prevDebt - p.pending_interest : 0;

        delete p.rate_segments;
        delete p.peg_rate_segments; // peg-debt fix: full close must clear peg debt too
        // WRITE-OFF PARITY: this `pending_interest` was booked into
        // `Debt.basket.pending_revenue` at accrual time and will now NEVER be
        // repaid, so it can never be collected either. Cancel it off the
        // ledger before zeroing or `pending_revenue` is stranded forever (Rust
        // cancels pending revenue against bad debt —
        // membrane-core contracts/cdp/src/contract.rs:909-919).
        if (p.pending_interest > 0 && address(debtContract) != address(0)) {
            debtContract.settleRevenue(p.pending_interest);
        }
        p.pending_interest = 0;

        if (borrowAssetCached != bytes32(0) && principalPortion > 0) {
            totalBorrowedAgainstAsset[borrowAssetCached] = CdpInternal.satSub(
                totalBorrowedAgainstAsset[borrowAssetCached], principalPortion
            );
            if (supplyCapIndex[borrowAssetCached] != 0) {
                SupplyCap storage scd = supplyCaps[supplyCapIndex[borrowAssetCached] - 1];
                scd.debt_total = CdpInternal.satSub(scd.debt_total, principalPortion);
            }
        }
        _retireDebt(principalPortion);

        uint256 nAssets = p.collateral_assets.length;
        for (uint256 i = 0; i < nAssets; ++i) {
            CdpInternal.CAsset storage cEntry = p.collateral_assets[i];
            uint256 amt = cEntry.asset_amount;
            if (amt == 0) continue;
            collateralRateAssurance[cEntry.asset_denom] = CdpInternal.satSub(
                collateralRateAssurance[cEntry.asset_denom], amt
            );
            if (supplyCapIndex[cEntry.asset_denom] != 0) {
                SupplyCap storage sca = supplyCaps[supplyCapIndex[cEntry.asset_denom] - 1];
                sca.current = CdpInternal.satSub(sca.current, amt);
            }
        }
        delete p.collateral_assets;

        delete _affiliations[positionId];
        p.exists = false;
    }

    /// @notice F1 — settle a PARTIAL liquidation: reduce the position by exactly
    ///         what the engine seized/repaid and keep it OPEN.
    /// @dev    - Debt: LIFO-drain `debtRepaid` (pending_interest first, then
    ///           rate_segments tail-first), mirroring `repay`.
    ///         - Collateral: set each asset to the engine's REMAINING amount,
    ///           decrement collateral-side ledgers by the seized delta, splice
    ///           fully-drained entries. Residual debt + collateral stay on the
    ///           position; it stays liquidatable again only if still insolvent
    ///           (enforced by the normal `liquidate` solvency gate).
    function _applyPartialLiquidation(
        StoredPosition storage p,
        uint256, /* positionId (unused; position stays open) */
        uint256 debtRepaid,
        bytes32[] memory remDenoms,
        uint256[] memory remAmounts
    ) internal {
        // H3: snapshot fixed totals before the drain (the caller `liquidate`
        // already accrued, so any expiry-driven cap release has happened).

        // [debt — LIFO drain by debtRepaid]
        uint256 remaining = debtRepaid;
        // LEDGER PARITY: this interest slice was booked into
        // `Debt.basket.pending_revenue` by `recordAccruedInterest`. It is
        // being retired here by liquidation proceeds, so settle it or the basket
        // ledger stays permanently inflated (nothing mints it any more).
        uint256 interestDrained = p.pending_interest >= remaining ? remaining : p.pending_interest;
        if (p.pending_interest >= remaining) {
            p.pending_interest -= remaining;
            remaining = 0;
        } else {
            remaining -= p.pending_interest;
            p.pending_interest = 0;
        }
        if (interestDrained > 0 && address(debtContract) != address(0)) {
            debtContract.settleRevenue(interestDrained);
        }
        // H1: ledgers track principal only — capture the principal portion
        // (debtRepaid minus the interest just drained) before the segment walk.
        uint256 principalRepaid = remaining;
        for (uint256 i = p.rate_segments.length; i > 0 && remaining > 0; --i) {
            CdpInternal.RateSegment storage seg = p.rate_segments[i - 1];
            if (seg.amount >= remaining) {
                seg.amount -= remaining;
                remaining = 0;
                if (seg.amount == 0) p.rate_segments.pop();
            } else {
                remaining -= seg.amount;
                p.rate_segments.pop();
            }
        }
        // Peg-debt fix: drain any leftover into peg_rate_segments (Rust default
        // order — regular pool first, then peg pool; debt_manager.rs
        // repay_segments_default_order). Without this, peg debt is minted but
        // NEVER repaid — totalPositionDebt counts it forever and a pure-peg
        // position can't be repaid or fully closed.
        for (uint256 i = p.peg_rate_segments.length; i > 0 && remaining > 0; --i) {
            CdpInternal.RateSegment storage pseg = p.peg_rate_segments[i - 1];
            if (pseg.amount >= remaining) {
                pseg.amount -= remaining;
                remaining = 0;
                if (pseg.amount == 0) p.peg_rate_segments.pop();
            } else {
                remaining -= pseg.amount;
                p.peg_rate_segments.pop();
            }
        }


        // [debt ledgers — decrement by the PRINCIPAL portion (H1)]
        bytes32 borrowAssetCached = p.borrowAsset;
        if (borrowAssetCached != bytes32(0) && principalRepaid > 0) {
            totalBorrowedAgainstAsset[borrowAssetCached] = CdpInternal.satSub(
                totalBorrowedAgainstAsset[borrowAssetCached], principalRepaid
            );
            if (supplyCapIndex[borrowAssetCached] != 0) {
                SupplyCap storage scd = supplyCaps[supplyCapIndex[borrowAssetCached] - 1];
                scd.debt_total = CdpInternal.satSub(scd.debt_total, principalRepaid);
            }
        }
        _retireDebt(principalRepaid);

        // [collateral — reduce each asset to its remaining; iterate backwards so
        //  splicing fully-drained entries is index-safe]
        for (uint256 i = p.collateral_assets.length; i > 0; --i) {
            CdpInternal.CAsset storage cEntry = p.collateral_assets[i - 1];
            uint256 orig = cEntry.asset_amount;
            uint256 rem = _lookupRemaining(cEntry.asset_denom, remDenoms, remAmounts);
            if (rem > orig) rem = orig; // never increase
            uint256 seized = orig - rem;
            if (seized > 0) {
                collateralRateAssurance[cEntry.asset_denom] = CdpInternal.satSub(
                    collateralRateAssurance[cEntry.asset_denom], seized
                );
                if (supplyCapIndex[cEntry.asset_denom] != 0) {
                    SupplyCap storage sca = supplyCaps[supplyCapIndex[cEntry.asset_denom] - 1];
                    sca.current = CdpInternal.satSub(sca.current, seized);
                }
            }
            cEntry.asset_amount = rem;
            if (rem == 0) _spliceCollateralEntry(p, i - 1);
        }
        // Position stays open (p.exists unchanged).
    }

    /// @notice F1 — look up a denom's remaining collateral in the engine's
    ///         result arrays; 0 when the asset was fully seized (absent).
    function _lookupRemaining(bytes32 denom, bytes32[] memory denoms, uint256[] memory amounts)
        internal
        pure
        returns (uint256)
    {
        for (uint256 i = 0; i < denoms.length; ++i) {
            if (denoms[i] == denom) return amounts[i];
        }
        return 0;
    }

    // -----------------------------------------------------------------
    // Action — ClosePosition (cdp.qnt:795-847)
    // -----------------------------------------------------------------

    /// @notice Close `closePercentage` (DECIMAL_FRACTIONAL) of the position.
    ///
    /// @dev    Audit C-5 fix — pulls CDT for the closed debt, pushes
    ///         pro-rata collateral back to the caller. Audit M-7 — the
    ///         function now takes `borrowAsset` so the per-asset borrow
    ///         ledger and supply-cap debt total are decremented.
    ///         Parity Min-1 — clamp percentage at 1e18 instead of revert.
    function closePosition(uint256 positionId, uint256 closePercentage, bytes32 borrowAsset)
        external
        nonReentrant
        notFrozen
    {
        StoredPosition storage p = _positions[positionId];
        if (!p.exists || p.owner != msg.sender) revert PositionNotFound(positionId);
        if (closePercentage == 0) revert ZeroAmount();

        // Parity Min-1 — Rust clamps closePercentage at 1e18 (positions.rs:1904-1907).
        uint256 clamped = closePercentage > MembraneConstants.DECIMAL_FRACTIONAL
            ? MembraneConstants.DECIMAL_FRACTIONAL
            : closePercentage;

        if (p.borrowAsset != bytes32(0) && p.borrowAsset != borrowAsset) {
            revert WrongBorrowAsset(p.borrowAsset, borrowAsset);
        }

        // [STEP 1: accrue + compute close amount]
        _accruePosition(p);

        // [STEP 1.1: take the PRE-op reading.]
        // Owner approval 2026-09-22 (Invariant B no-worse rule). Taken AFTER
        // accrual for the same reason as `repay`: interest that predates the
        // caller is not something their close did.
        // NO POKE HERE (refuter M-1) — see `repay` STEP 1.1: nothing between
        // this reading and the STEP 7 assert pokes the glide, so both see the
        // same line regardless, and the crank is not this path's job.
        (uint256 preDebt, uint256 preColl) = _solvencyPair(p);
        // [/STEP 1.1]

        uint256 totalDebt = CdpInternal.totalPositionDebt(_loadMemPosition(p));
        uint256 closeAmount = MembraneMath.mulRatio(clamped, totalDebt, MembraneConstants.DECIMAL_FRACTIONAL);
        // [/STEP 1]

        // [STEP 2: pull and burn CDT (audit C-5 fix)]
        // The interest slice of `closeAmount` is COLLECTED revenue, exactly
        // as in `repay` STEP 2 — the closer pays it in real CDT. Burning it
        // would destroy stakers' revenue and leave `pending_revenue` stranded.
        // Rust routes close/liquidation repayments through the same
        // `credit_burn_rev_msg` split (cdp/src/positions.rs:3683-3812).
        uint256 closeInterest = p.pending_interest >= closeAmount ? closeAmount : p.pending_interest;
        if (closeAmount > 0 && address(debtContract) != address(0)) {
            IERC20 cdt = IERC20(address(debtContract.cdt()));
            Tokenfactory.pull(cdt, msg.sender, address(this), closeAmount);
            Tokenfactory.burn(cdt, address(this), closeAmount - closeInterest);
            // The interest slice is forwarded in STEP 3.5, after the drain —
            // see the CEI note there.
        }
        // [/STEP 2]

        // [STEP 3: LIFO drain]
        uint256 remaining = closeAmount;
        if (p.pending_interest >= remaining) {
            p.pending_interest -= remaining;
            remaining = 0;
        } else {
            remaining -= p.pending_interest;
            p.pending_interest = 0;
        }
        // H1: ledgers track principal only — capture the principal portion
        // (closeAmount minus the interest just drained) before the segment walk.
        uint256 principalPaid = remaining;
        for (uint256 i = p.rate_segments.length; i > 0 && remaining > 0; --i) {
            CdpInternal.RateSegment storage seg = p.rate_segments[i - 1];
            if (seg.amount >= remaining) {
                seg.amount -= remaining;
                remaining = 0;
                if (seg.amount == 0) p.rate_segments.pop();
            } else {
                remaining -= seg.amount;
                p.rate_segments.pop();
            }
        }
        // Peg-debt fix: drain any leftover into peg_rate_segments (Rust default
        // order — regular pool first, then peg pool; debt_manager.rs
        // repay_segments_default_order). Without this, peg debt is minted but
        // NEVER repaid — totalPositionDebt counts it forever and a pure-peg
        // position can't be repaid or fully closed.
        for (uint256 i = p.peg_rate_segments.length; i > 0 && remaining > 0; --i) {
            CdpInternal.RateSegment storage pseg = p.peg_rate_segments[i - 1];
            if (pseg.amount >= remaining) {
                pseg.amount -= remaining;
                remaining = 0;
                if (pseg.amount == 0) p.peg_rate_segments.pop();
            } else {
                remaining -= pseg.amount;
                p.peg_rate_segments.pop();
            }
        }
        _retireDebt(principalPaid);
        // [/STEP 3]

        // [STEP 3.5: forward the interest slice as revenue]
        // CEI, matching `repay` STEP 3.5: the cross-organ call runs only after
        // every mutation to `p` has settled.
        if (closeInterest > 0 && address(debtContract) != address(0)) {
            _collectInterestRevenue(p, IERC20(address(debtContract.cdt())), closeInterest);
        }
        // [/STEP 3.5]

        // [STEP 4: per-asset borrow ledger (audit M-7) — principal only (H1)]
        totalBorrowedAgainstAsset[borrowAsset] = CdpInternal.satSub(totalBorrowedAgainstAsset[borrowAsset], principalPaid);
        if (supplyCapIndex[borrowAsset] != 0) {
            SupplyCap storage sc = supplyCaps[supplyCapIndex[borrowAsset] - 1];
            sc.debt_total = CdpInternal.satSub(sc.debt_total, principalPaid);
        }
        // [/STEP 4]


        // [STEP 5: debtMinimum post-decrement (audit M-5)]
        uint256 remainingDebt = CdpInternal.totalPositionDebt(_loadMemPosition(p));
        if (remainingDebt > 0 && remainingDebt < debtMinimum) {
            revert DebtBelowMinimum(remainingDebt);
        }
        // [/STEP 5]

        // [STEP 6: pay out residual collateral pro-rata to the close pct
        //          and splice now-empty entries]
        // Audit Class A — closePosition was previously dropping the
        // collateral payout entirely. We compute the pro-rata share per
        // asset and push it back via Tokenfactory.send.
        if (clamped > 0) {
            uint256 n = p.collateral_assets.length;
            for (uint256 i = 0; i < n; ++i) {
                CdpInternal.CAsset storage entry = p.collateral_assets[i];
                uint256 payout = MembraneMath.mulRatio(
                    entry.asset_amount, clamped, MembraneConstants.DECIMAL_FRACTIONAL
                );
                if (payout == 0) continue;
                entry.asset_amount = CdpInternal.satSub(entry.asset_amount, payout);

                collateralRateAssurance[entry.asset_denom] = CdpInternal.satSub(
                    collateralRateAssurance[entry.asset_denom], payout
                );
                if (supplyCapIndex[entry.asset_denom] != 0) {
                    SupplyCap storage sc = supplyCaps[supplyCapIndex[entry.asset_denom] - 1];
                    sc.current = CdpInternal.satSub(sc.current, payout);
                }

                // CUSTODY ROUTING — must mirror `withdraw` STEP 3. An isolated
                // position's collateral physically lives in its clone, NOT in
                // this contract's pooled balance, so an unconditional
                // `Tokenfactory.send` from the pool either reverts (pool short)
                // or PAYS THE CLOSER OUT OF OTHER USERS' POOLED FUNDS. `withdraw`
                // has always branched here; `closePosition` did not, and no test
                // covered it because custody used to require the explicit
                // `ensureUsdcCustody` opt-in. The CUSTODY_VALUE_FLOOR promotion
                // makes isolation AUTOMATIC at $5, which turns a latent hole into
                // a default-reachable one — hence the fix ships with the floor.
                IERC20 token = assetToken[entry.asset_denom];
                if (address(token) != address(0)) {
                    address custodyClone = custodyOf[positionId];
                    if (isCustodiedDenom(entry.asset_denom) && custodyClone != address(0)) {
                        IPositionCustody(custodyClone).pushOut(address(token), msg.sender, payout);
                    } else {
                        Tokenfactory.send(token, msg.sender, payout);
                    }
                }
                emit Withdraw(msg.sender, positionId, entry.asset_denom, payout);
            }
            // Splice any entry that hit zero after the payout. We walk
            // back-to-front so each splice doesn't shift subsequent indices.
            for (uint256 i = p.collateral_assets.length; i > 0; --i) {
                if (p.collateral_assets[i - 1].asset_amount == 0) {
                    _spliceCollateralEntry(p, i - 1);
                }
            }
        }
        // [/STEP 6]

        // [STEP 6.5: custody reconciliation.] A close drops the position's
        // collateral value; below CUSTODY_VALUE_FLOOR — including a 100% close,
        // which empties the basket entirely — the clone is swept back into the
        // pool and returned to the free-list, so a closed position never strands
        // a clone that EIP-6780 makes impossible to reclaim. A frozen clone is
        // left for the blacklist-auction path.
        _reconcileCustody(positionId, p);
        // [/STEP 6.5]

        // Audit M-8 — clear affiliations once the position fully closes.
        if (clamped == MembraneConstants.DECIMAL_FRACTIONAL) {
            delete _affiliations[positionId];
        }

        emit PositionClosed(msg.sender, positionId);

        _assertCollateralRateAlignment();

        // [STEP 7: Invariant B — post-op per-position solvency (no-worse).]
        //         Skip on a 100% close — the position has no residual debt and
        //         we'd just be doing a trivial-zero check.
        //         Owner approval 2026-09-22: a partial close is repay-shaped,
        //         so the no-worse rule lets it through whenever it improves
        //         the ratio — the same cure path repay now has.
        if (clamped != MembraneConstants.DECIMAL_FRACTIONAL) {
            _assertPositionSolventPostOp(p, preDebt, preColl);
        }
    }

    // -----------------------------------------------------------------
    // Action — Accrue (cdp.qnt:774-793)
    // -----------------------------------------------------------------

    /// @notice Drive interest accrual on a list of positions (Rust
    ///         `external_accrue_call`, rates.rs:268-324).
    ///
    /// @dev    Audit C-4 + parity C-3 — `elapsed` parameter REMOVED.
    ///         Elapsed is derived internally from `position.lastAccrued`
    ///         (per-position) and `Debt.basket.last_accrued` (global).
    ///         `notFrozen` modifier added.
    function accrue(address positionOwner, uint256[] calldata positionIds)
        external
        nonReentrant
        notFrozen
    {
        // [STEP 1: per-position accrual loop]
        // Rust loops `external_accrue_call` over caller-supplied ids
        // and dispatches `accrue` per position. The per-position
        // accrual is encapsulated in `_accruePosition`.
        // Q85: ONE refresh of the floating rate for the whole call. With an
        // empty `positionIds` this is the permissionless poke that advances
        // the rate clock (docs/Q85-FLOATING-DEBT-DESIGN.md §7).
        uint256 index = _refreshAdaptiveRate(false);
        for (uint256 i = 0; i < positionIds.length; ++i) {
            StoredPosition storage p = _positions[positionIds[i]];
            if (!p.exists || p.owner != positionOwner) revert PositionNotFound(positionIds[i]);
            _accruePositionAt(p, index);
            // INVARIANT B REMOVED HERE — owner approval 2026-09-22, closing
            // parity-audit §3 row 5b. Accrual is not an operation the position
            // chose and it moves no collateral; interest pushing a position
            // past its line is the EXPECTED pre-liquidation state, not an
            // invariant breach. Asserting solvency here made `accrue` revert
            // on exactly the positions that most needed accruing, which — with
            // `liquidate` gating on the stored snapshot — left them unable to
            // accrue, unable to partially repay, and unable to be liquidated.
            // Solvency is enforced where it belongs: at `liquidate`, which now
            // refreshes the line before its gate (STEP 2.3).
        }
        // [/STEP 1]

        // NOTE: the former STEP 2 ("global pending_revenue tick on Debt")
        //       is DELETED. It called `Debt.accrueInterest(elapsed)`, which
        //       recomputed interest from an aggregate
        //       `cdt_minted * base_rate * elapsed` formula that bore no
        //       relation to the per-position figures STEP 1 had just booked
        //       — a second, unreconcilable interest ledger. `_accruePosition`
        //       now books `basket.pending_revenue` directly with the same
        //       `discounted` value it adds to `pending_interest`, exactly as
        //       Rust does in one loop (rates.rs:1280-1282). There is no
        //       global accumulator left to tick.

        _assertCollateralRateAlignment();
    }

    // NOTE: `accrueGlobal()` DELETED alongside the STEP 2 tick above. It was
    //       a keeper shim whose only job was to drive the global accumulator
    //       that no longer exists; with per-position booking there is nothing
    //       to accrue without naming positions. Keepers must call
    //       `accrue(owner, positionIds)`.

    // -----------------------------------------------------------------
    // Action — SetAffiliate (cdp.qnt:943-978)
    // -----------------------------------------------------------------

    /// @notice Register or update an affiliate for a position.
    /// @dev    Parity M-2 / M-3 — `fee == 0` is allowed (free-tier
    ///         attribution); existing affiliates can update their own fee
    ///         by re-calling from their own address.
    function setAffiliate(uint256 positionId, address affiliate, uint256 fee, bytes32 label)
        external
        nonReentrant
    {
        StoredPosition storage p = _positions[positionId];
        if (!p.exists || p.owner != msg.sender) revert PositionNotFound(positionId);
        if (affiliate == address(0)) revert ZeroAddress();
        if (fee > affiliateFeeMax) revert AffiliateFeeAboveMax(fee, affiliateFeeMax);

        // Parity M-3 — find an existing entry by affiliate address. If
        // present, only the affiliate itself may rewrite its fee.
        AffiliateData[] storage list = _affiliations[positionId];
        for (uint256 i = 0; i < list.length; ++i) {
            if (list[i].affiliate == affiliate) {
                if (msg.sender != affiliate && msg.sender != p.owner) {
                    revert NotOwner();
                }
                list[i].fee = fee;
                list[i].label = label;
                // R77: `timeAffiliated` is NOT rewritten. It is when this row
                // became the position's affiliate, and the list must stay in
                // time order for the split in `forwardInterestRevenue`.
                emit AffiliateAdded(positionId, affiliate, fee);
                return;
            }
        }
        if (list.length >= AFFILIATE_LIMIT_PER_POS) revert AffiliateLimitReached();
        list.push(AffiliateData({affiliate: affiliate, fee: fee, label: label, timeAffiliated: uint64(block.timestamp)}));
        emit AffiliateAdded(positionId, affiliate, fee);
    }

    function affiliationsLength(uint256 positionId) external view returns (uint256) {
        return _affiliations[positionId].length;
    }

    // -----------------------------------------------------------------
    // Bad-debt waterfall — BAD_DEBT_WATERFALL.md §§1-5
    // -----------------------------------------------------------------

    /// @notice Liquidation-engine entrypoint to record residual bad debt
    ///         and immediately route through the 5-step cascade.
    /// @dev    Audit M-3 — only the LiquidationEngine may call this.
    ///         NOTE: `nonReentrant` is INTENTIONALLY OMITTED. This is an
    ///         intra-protocol callback invoked from inside `liquidate()` →
    ///         `LiquidationEngine.liquidate()` → `Cdp.recordPendingBadDebt()`.
    ///         Auth is gated to `onlyEngine`; the protocol-internal cascade
    ///         does not constitute reentrancy by an external attacker.
    // REENTRANCY: intra-protocol callback gated by onlyEngine; nonReentrant would deadlock the cascade
    function recordPendingBadDebt(bytes32 asset, uint256 amount) external onlyEngine {
        // Q89 merge: the curator line read the active liquidation target from
        // `repayPropagation`, which `master` removed (PROPOSAL D2, gas). The
        // target is carried in transient storage instead (see
        // `_liqActivePositionId`), so no storage slot is written per call.
        if (_liqActive) _recordBadDebtRecoveryDue(_liqActivePositionId, asset, amount);
        pendingBadDebt += amount;
        uint256 head = pendingBadDebt;
        pendingBadDebt = 0;
        _absorbBadDebt(asset, head);
    }

    /// @dev The liquidation callback is synchronous and the deployment list is
    ///      capped at three entries. `deployedAmount` is refreshed by allocator
    ///      callbacks before the engine reaches its terminal bad-debt step.
    function _hasSurvivingDeploymentPrincipal(StoredPosition storage p) internal view returns (bool) {
        uint256 n = p.deployedTo.length;
        for (uint256 i; i < n; ++i) {
            if (p.deployedTo[i].deployedAmount != 0) return true;
        }
        return false;
    }

    function _recordBadDebtRecoveryDue(uint256 positionId, bytes32 asset, uint256 amount) internal {
        if (amount == 0 || !_hasSurvivingDeploymentPrincipal(_positions[positionId])) return;
        uint256 cumulativeDue = badDebtRecoveryDue[positionId] + amount;
        badDebtRecoveryDue[positionId] = cumulativeDue;
        emit BadDebtRecoveryDueRecorded(positionId, asset, amount, cumulativeDue);
    }

    /// @notice Internal 8-step cascade per BAD_DEBT_WATERFALL.md. Each capital
    ///         step is preceded by a "revenue stop" (PORT DIVERGENCE) that
    ///         drains that tranche's pending epoch revenue before its capital,
    ///         so yield is lost before principal (strict per-tranche seniority).
    function _absorbBadDebt(bytes32 asset, uint256 amount) internal {
        uint256 residual = amount;

        // [STEP 1: Reserve drain — §1]
        // H5: every cross-organ absorber below is wrapped in try/catch. A
        // revert in any single sink (bug, pause, upgrade-in-progress) must NOT
        // brick `liquidate()` system-wide; the step simply absorbs 0 and the
        // residual flows to the next waterfall stage.
        uint256 reserveAbsorbed = 0;
        if (address(revenueDistributor) != address(0) && residual > 0) {
            try revenueDistributor.absorbFromReserve(residual) returns (uint256 a) {
                reserveAbsorbed = a;
            } catch {
                reserveAbsorbed = 0;
            }
            residual -= reserveAbsorbed;
        }
        // [/STEP 1]

        // Snapshot pending revenue + split ratios ONCE so the three per-tranche
        // stops (§2/§4/§6) size against a frozen base — draining disco's share
        // must not shrink junior's. Each cap = pending * ratio; Σ caps ≤ pending
        // (ratios sum ≤ 1e18). `absorbFromPendingRevenue` re-clamps to the live
        // pool, so a cap can never overdraw.
        uint256 discoRevCap;
        uint256 juniorRevCap;
        uint256 seniorRevCap;
        if (address(revenueDistributor) != address(0)) {
            // H5: a revert here leaves all three caps at 0 (revenue stops become
            // no-ops) rather than bricking the cascade.
            try revenueDistributor.epochRevenueAccumulation(asset) returns (uint256 pending) {
                if (pending > 0) {
                    try revenueDistributor.revenueSplit() returns (uint256 dR, uint256 jR, uint256 sR, uint256) {
                        discoRevCap = (pending * dR) / MembraneConstants.DECIMAL_FRACTIONAL;
                        juniorRevCap = (pending * jR) / MembraneConstants.DECIMAL_FRACTIONAL;
                        seniorRevCap = (pending * sR) / MembraneConstants.DECIMAL_FRACTIONAL;
                    } catch {}
                }
            } catch {}
        }

        // [STEP 2: Disco revenue stop — §2] disco yield before disco capital
        uint256 discoRevAbsorbed = _pendingRevenueStop(asset, residual, discoRevCap);
        residual -= discoRevAbsorbed;
        // [/STEP 2]

        // [STEP 3: Disco auction reservation — §3]
        uint256 discoReserved = 0;
        if (address(ltvDisco) != address(0) && residual > 0) {
            try ltvDisco.queueAuction(asset, residual) returns (uint256 r) {
                discoReserved = r;
            } catch {
                discoReserved = 0;
            }
            residual -= discoReserved;
        }
        // [/STEP 3]

        // [STEP 4: Junior revenue stop — §4] junior yield before junior capital
        uint256 juniorRevAbsorbed = _pendingRevenueStop(asset, residual, juniorRevCap);
        residual -= juniorRevAbsorbed;
        // [/STEP 4]

        // [STEP 5: Junior tranche slash — §5]
        uint256 juniorAbsorbed = 0;
        if (address(transmuterJunior) != address(0) && residual > 0) {
            try transmuterJunior.absorbFromJunior(asset, residual) returns (uint256 a) {
                juniorAbsorbed = a;
            } catch {
                juniorAbsorbed = 0;
            }
            residual -= juniorAbsorbed;
        }
        // [/STEP 5]

        // [STEP 6: Senior revenue stop — §6] senior yield before senior capital
        uint256 seniorRevAbsorbed = _pendingRevenueStop(asset, residual, seniorRevCap);
        residual -= seniorRevAbsorbed;
        // [/STEP 6]

        // [STEP 7: Senior tranche slash — §7]
        uint256 seniorAbsorbed = 0;
        uint256 haircut = residual;
        if (address(transmuterSenior) != address(0) && residual > 0) {
            try transmuterSenior.absorbFromSenior(asset, residual) returns (uint256 absorbed, uint256 newResidual) {
                seniorAbsorbed = absorbed;
                haircut = newResidual;
            } catch {
                // H5: senior absorber reverted — nothing absorbed, full residual
                // becomes the haircut (recapitalized later by the global recap).
                seniorAbsorbed = 0;
                haircut = residual;
            }
        }
        // [/STEP 7]

        // [STEP 8: haircut recorded inside Transmuter — §8; recapitalized later
        //          by the global largest-first recap in RevenueDistributor]
        emit BadDebtAbsorbed(
            asset,
            amount,
            reserveAbsorbed,
            discoRevAbsorbed,
            discoReserved,
            juniorRevAbsorbed,
            juniorAbsorbed,
            seniorRevAbsorbed,
            seniorAbsorbed,
            haircut
        );
        // [/STEP 8]
    }

    /// @notice One revenue stop: drain+burn up to `min(residual, cap)` of the
    ///         asset's pending epoch revenue against bad debt. `cap` is the
    ///         tranche's frozen ratio share (0 ⇒ no-op).
    function _pendingRevenueStop(bytes32 asset, uint256 residual, uint256 cap)
        internal
        returns (uint256 absorbed)
    {
        if (residual == 0 || cap == 0 || address(revenueDistributor) == address(0)) {
            return 0;
        }
        uint256 want = residual < cap ? residual : cap;
        // H5: fault isolation — a reverting revenue distributor must not brick
        // the whole liquidation cascade (which would freeze liquidations
        // system-wide). On revert this stop absorbs 0 and the residual carries
        // forward to the next waterfall step (ultimately a larger haircut).
        try revenueDistributor.absorbFromPendingRevenue(asset, want) returns (uint256 a) {
            absorbed = a;
        } catch {
            absorbed = 0;
        }
    }

    // -----------------------------------------------------------------
    // Stream 4 — Deployment-vault registration & engine-only recall sinks
    //
    // REMEDIATION (Stream 4 / DV-1..DV-5). See AUTONOMOUS_COLLATERAL.md
    // §11 for the user-facing model. Rust ref:
    //   contracts/cdp/src/liquidations.rs:600-689
    //
    // Flow on liquidation:
    //   LE._step1_5_venueRecall walks `position.deployedTo[]`. For each
    //   non-banned entry it:
    //     a) queries `IDeployableVenue.retrievableCdt(owner)` with
    //        VENUE_VIEW_GAS_LIMIT gas;
    //     b) calls `IDeployableVenue.repayUserDebt(owner, amount)` with
    //        VENUE_CALL_GAS_LIMIT gas;
    //     c) measures the actual CDT transferred to the CDP via
    //        balance-delta (NEVER trust the venue's return value);
    //     d) invokes `applyVenueRecall(positionId, venue, delta)` to
    //        reduce position debt by the measured amount;
    //     e) on revert / zero-delta / out-of-gas the venue is GLOBAL-
    //        BANNED via `markVenueLiquidationFailed`.
    //
    // Why GLOBAL ban (DV-2): a venue that misbehaves for one user is
    // almost certainly buggy / actively malicious for ALL users. Per-
    // position bans would let a malicious venue keep griefing fresh
    // positions. Global bans + the 150k/1.2m gas budgets together cap
    // griefing at one wasted liquidation per ban-window per venue.
    // -----------------------------------------------------------------

    /// @notice CuratorAllocator-only allocation callback. The allocation and
    ///         this binding are one transaction, so any failed ownership,
    ///         operator, cap, or ban check rolls the vault deposit back.
    function bindCuratorAllocation(
        uint256 positionId,
        address user,
        address venue,
        address operator
    ) external {
        if (msg.sender != curatorAllocator) revert NotCuratorAllocator(msg.sender);
        StoredPosition storage p = _positions[positionId];
        if (!p.exists || p.owner != user) revert PositionNotFound(positionId);
        if (operator != user && !positionOperator[user][operator]) revert NotPositionOwner();

        uint64 bannedUntil = globalVenueBannedUntil[venue];
        if (bannedUntil > block.timestamp) revert VenueGloballyBanned(venue, bannedUntil);

        uint256 principal = _curatorPrincipal(user, venue);
        if (principal == 0) revert VenueHasNoFunds(venue);

        uint256 claimedPosition = venueCoverageClaimedBy[user][venue];
        if (claimedPosition != 0 && claimedPosition != positionId) {
            revert PositionBindingClaimed(user, venue, claimedPosition);
        }

        uint256 n = p.deployedTo.length;
        for (uint256 i = 0; i < n; ++i) {
            if (p.deployedTo[i].venue == venue) {
                p.deployedTo[i].deployedAmount = principal;
                venueCoverageClaimedBy[user][venue] = positionId;
                emit DeploymentVenueRegistered(positionId, venue, principal);
                return;
            }
        }
        if (n >= MAX_DEPLOYMENT_VENUES_PER_POSITION) {
            revert TooManyDeploymentVenues(MAX_DEPLOYMENT_VENUES_PER_POSITION);
        }
        p.deployedTo.push(DeploymentVenue({venue: venue, deployedAmount: principal}));
        venueCoverageClaimedBy[user][venue] = positionId;
        emit DeploymentVenueRegistered(positionId, venue, principal);
    }

    /// @notice CuratorAllocator-only principal update. Partial burns update the
    ///         informational pointer amount; a zero balance atomically releases
    ///         the one-position stamp and removes the liquidation pointer.
    function syncCuratorPrincipal(uint256 positionId, address user, address venue) external {
        if (msg.sender != curatorAllocator) revert NotCuratorAllocator(msg.sender);
        uint256 principal = _curatorPrincipal(user, venue);
        StoredPosition storage p = _positions[positionId];

        if (principal == 0) {
            if (venueCoverageClaimedBy[user][venue] == positionId) {
                delete venueCoverageClaimedBy[user][venue];
            }
            // Closed positions retain their owner and bounded recall storage.
            // Remove that stale pointer on the final principal burn as well.
            if (p.owner == user) _removeDeploymentPointer(p, venue, positionId);
            return;
        }

        if (!p.exists) {
            // A terminal liquidation closes the Cdp position independently of
            // the user's CuratorVault shares. Keep the exact tuple bound until
            // its measured principal reaches zero so partial exits remain live
            // without allowing that principal to move to another position.
            if (venueCoverageClaimedBy[user][venue] == positionId) return;
            revert PositionNotFound(positionId);
        }
        if (p.owner != user) revert PositionNotFound(positionId);
        if (venueCoverageClaimedBy[user][venue] != positionId) return;
        uint256 n = p.deployedTo.length;
        for (uint256 i = 0; i < n; ++i) {
            if (p.deployedTo[i].venue == venue) {
                p.deployedTo[i].deployedAmount = principal;
                return;
            }
        }
    }

    function _removeDeploymentPointer(
        StoredPosition storage p,
        address venue,
        uint256 positionId
    ) internal {
        uint256 n = p.deployedTo.length;
        for (uint256 i = 0; i < n; ++i) {
            if (p.deployedTo[i].venue != venue) continue;
            if (i != n - 1) p.deployedTo[i] = p.deployedTo[n - 1];
            p.deployedTo.pop();
            emit DeploymentVenueDeregistered(positionId, venue);
            return;
        }
    }

    function _curatorPrincipal(address user, address venue) internal view returns (uint256 principal) {
        address allocator = curatorAllocator;
        if (allocator.code.length == 0) return 0;
        try ICuratorAllocatorCoverage(allocator).principalOf{gas: VENUE_VIEW_GAS_LIMIT}(user, venue)
        returns (uint256 measured) {
            principal = measured;
        } catch {}
    }

    /// @notice Engine-only: apply a recalled CDT amount against a
    ///         position's debt. Called by `LiquidationEngine._step1_5_venueRecall`
    ///         AFTER measuring the balance-delta of an
    ///         `IDeployableVenue.repayUserDebt` call.
    /// @dev    REMEDIATION (Stream 4 / DV-3, DV-7):
    ///         - Reduces debt LIFO (pending_interest first, then rate
    ///           segments from the tail), mirroring `repay`'s drain.
    ///         - Decrements per-asset borrow ledgers + supply-cap debt
    ///           counters so invariants stay consistent.
    ///         - Decrements `creditMinted` by the same amount.
    ///         - Updates the (informational) `deployedAmount` for the
    ///           matching venue entry.
    ///         - Does NOT touch the venue's banned status — successful
    ///           recall leaves the venue in good standing.
    ///         No re-entrancy guard: this is an intra-protocol callback
    ///         from the LE inside its own non-reentrant `liquidate` frame.
    function applyVenueRecall(uint256 positionId, address venue, uint256 recalledAmount)
        external
        onlyEngine
    {
        if (recalledAmount == 0) return;
        StoredPosition storage p = _positions[positionId];
        // The LE never calls this for non-existent positions; defensive
        // exit keeps the surface honest.
        if (!p.exists) return;

        // Track this recall so the partial-liquidation settlement can net it out
        // of the engine's `debtRepaid` (which also includes it) and avoid
        // retiring/draining the recalled principal twice. Accumulate the ENGINE's
        // `recalledAmount` (== what it added to `debtRepaid`), not the internally
        // clamped `toDrain`, so the subtraction removes exactly the engine's
        // contribution even in the defensive-clamp edge.
        _recalledDebtThisLiq += recalledAmount;

        // [STEP 1: cap recall at position's live debt — the LE caps at
        //          (totalDebt - totalRepaid) but a parallel mutation
        //          (interest accrual) could leave the on-storage debt
        //          slightly under. Clamp so we never underflow.]
        uint256 currentDebt = CdpInternal.totalPositionDebt(_loadMemPosition(p));
        uint256 toDrain = recalledAmount > currentDebt ? currentDebt : recalledAmount;
        // [/STEP 1]

        // [STEP 2: LIFO drain — pending_interest first, then rate segments
        //          from the tail. Mirrors `repay` Step 3.]
        uint256 remaining = toDrain;
        // LEDGER PARITY: this interest slice was booked into
        // `Debt.basket.pending_revenue` by `recordAccruedInterest`. It is
        // being retired here by a venue recall, so settle it or the basket
        // ledger stays permanently inflated (nothing mints it any more).
        uint256 interestDrained = p.pending_interest >= remaining ? remaining : p.pending_interest;
        if (p.pending_interest >= remaining) {
            p.pending_interest -= remaining;
            remaining = 0;
        } else {
            remaining -= p.pending_interest;
            p.pending_interest = 0;
        }
        if (interestDrained > 0 && address(debtContract) != address(0)) {
            debtContract.settleRevenue(interestDrained);
        }
        // H1: ledgers track principal only — capture the principal portion
        // (toDrain minus the interest just drained) before the segment walk.
        uint256 principalDrained = remaining;
        for (uint256 i = p.rate_segments.length; i > 0 && remaining > 0; --i) {
            CdpInternal.RateSegment storage seg = p.rate_segments[i - 1];
            if (seg.amount >= remaining) {
                seg.amount -= remaining;
                remaining = 0;
                if (seg.amount == 0) p.rate_segments.pop();
            } else {
                remaining -= seg.amount;
                p.rate_segments.pop();
            }
        }
        // Peg-debt fix: drain any leftover into peg_rate_segments (Rust default
        // order — regular pool first, then peg pool; debt_manager.rs
        // repay_segments_default_order). Without this, peg debt is minted but
        // NEVER repaid — totalPositionDebt counts it forever and a pure-peg
        // position can't be repaid or fully closed.
        for (uint256 i = p.peg_rate_segments.length; i > 0 && remaining > 0; --i) {
            CdpInternal.RateSegment storage pseg = p.peg_rate_segments[i - 1];
            if (pseg.amount >= remaining) {
                pseg.amount -= remaining;
                remaining = 0;
                if (pseg.amount == 0) p.peg_rate_segments.pop();
            } else {
                remaining -= pseg.amount;
                p.peg_rate_segments.pop();
            }
        }
        // [/STEP 2]

        // [STEP 3: cross-organ ledgers — principal only (H1)]
        _retireDebt(principalDrained);
        bytes32 ba = p.borrowAsset;
        if (ba != bytes32(0)) {
            totalBorrowedAgainstAsset[ba] = CdpInternal.satSub(totalBorrowedAgainstAsset[ba], principalDrained);
            if (supplyCapIndex[ba] != 0) {
                SupplyCap storage sc = supplyCaps[supplyCapIndex[ba] - 1];
                sc.debt_total = CdpInternal.satSub(sc.debt_total, principalDrained);
            }
        }
        // [/STEP 3]

        // STEP 4 intentionally has no pointer mutation. The venue burns the
        // user's shares before this callback, and CuratorAllocator's
        // authenticated `onSharesBurned` callback synchronizes the measured
        // principal into `deployedAmount`. Decrementing it again here would
        // double-count the same recall.

        // [STEP 5: burn the recalled CDT to keep `creditMinted` in lockstep
        //          with the live token supply. WHY HERE: the LE forwarded
        //          the recalled CDT to this contract via `safeTransfer`
        //          BEFORE calling `applyVenueRecall`, so the tokens sit on
        //          our balance. Burning them retires the debt physically.
        //          Atomicity: any missing token, short balance, or failed burn
        //          reverts the whole synchronous recall. That rolls back the
        //          venue withdrawal, transfers and every ledger mutation above
        //          instead of recording retired debt against live CDT supply.]
        if (address(debtContract) == address(0)) revert RecallBurnUnavailable();
        IERC20 cdt = IERC20(address(debtContract.cdt()));
        if (address(cdt) == address(0)) revert RecallBurnUnavailable();
        uint256 selfBalance = cdt.balanceOf(address(this));
        if (selfBalance < toDrain) revert RecallTokenShortfall(toDrain, selfBalance);
        IMintableBurnableERC20(address(cdt)).burn(address(this), toDrain);
        // [/STEP 5]

        emit VenueRecallSucceeded(positionId, venue, toDrain);
    }

    /// @notice Engine-only: mark a venue's liquidation attempt as failed and
    ///         GLOBAL-ban further recall attempts for `VENUE_BAN_DURATION`.
    /// @dev    REMEDIATION (Stream 4 / DV-2, DV-5):
    ///         - Called by the LE when `retrievableCdt` reverts /
    ///           out-of-gases, when `repayUserDebt` reverts, or when the
    ///           balance-delta after `repayUserDebt` is zero.
    ///         - Retains the position pointer and one-position coverage stamp:
    ///           the ban is operational only and deployed principal remains
    ///           zero-interest coverage while the venue is temporarily skipped.
    ///         - Sets or extends `globalVenueBannedUntil[venue]`.
    ///         - Subsequent liquidations skip the venue entirely; allocator
    ///           binding rejects new principal until the ban expires.
    function markVenueLiquidationFailed(uint256 positionId, address venue)
        external
        onlyEngine
    {
        uint64 bannedUntil = uint64(block.timestamp + VENUE_BAN_DURATION);
        uint64 currentBan = globalVenueBannedUntil[venue];
        if (currentBan > bannedUntil) bannedUntil = currentBan;
        globalVenueBannedUntil[venue] = bannedUntil;
        emit VenueLiquidationFailed(positionId, venue, bannedUntil);
    }

    /// @notice External view: snapshot of the position's deployment-vault
    ///         pointer list. Used by `LiquidationEngine._step1_5_venueRecall`
    ///         and useful for off-chain monitoring.
    /// @dev    REMEDIATION (Stream 4 / DV-6). Returns a memory copy so the
    ///         engine can iterate without paying repeated SLOADs in
    ///         storage-ref form. The list is bounded by
    ///         `MAX_DEPLOYMENT_VENUES_PER_POSITION`.
    function getDeployedTo(uint256 positionId) external view returns (DeploymentVenue[] memory list) {
        StoredPosition storage p = _positions[positionId];
        uint256 n = p.deployedTo.length;
        list = new DeploymentVenue[](n);
        for (uint256 i = 0; i < n; ++i) {
            list[i] = p.deployedTo[i];
        }
    }

    /// @notice External view: how many deployment venues a position has.
    /// @dev    REMEDIATION (Stream 4 / DV-6). Cheap probe useful for the
    ///         registration UX (avoid encoding a revert just to ask).
    function deployedToLength(uint256 positionId) external view returns (uint256) {
        return _positions[positionId].deployedTo.length;
    }

    /// @notice Auction-termination shortfall re-entry (BAD_DEBT_WATERFALL §2.3).
    function handleAuctionShortfall(bytes32 asset, uint256 shortfall)
        external
        override
        nonReentrant
        onlyAuction
    {
        uint256 residual = shortfall;

        // FRESH snapshot of pending revenue + junior/senior ratios at shortfall
        // time (a later tx than the original cascade; revenue already burned in
        // pass 1 is gone, so no double-burn). No Disco stop here — Disco capital
        // is not slashed on the shortfall path. Junior/senior revenue stops
        // precede their capital, same as `_absorbBadDebt`.
        uint256 juniorRevCap;
        uint256 seniorRevCap;
        if (address(revenueDistributor) != address(0)) {
            uint256 pending = revenueDistributor.epochRevenueAccumulation(asset);
            if (pending > 0) {
                (, uint256 jR, uint256 sR,) = revenueDistributor.revenueSplit();
                juniorRevCap = (pending * jR) / MembraneConstants.DECIMAL_FRACTIONAL;
                seniorRevCap = (pending * sR) / MembraneConstants.DECIMAL_FRACTIONAL;
            }
        }

        // Junior revenue stop → junior capital.
        uint256 juniorRevAbsorbed = _pendingRevenueStop(asset, residual, juniorRevCap);
        residual -= juniorRevAbsorbed;
        uint256 juniorAbsorbed = 0;
        if (address(transmuterJunior) != address(0) && residual > 0) {
            juniorAbsorbed = transmuterJunior.absorbFromJunior(asset, residual);
            residual -= juniorAbsorbed;
        }

        // Senior revenue stop → senior capital.
        uint256 seniorRevAbsorbed = _pendingRevenueStop(asset, residual, seniorRevCap);
        residual -= seniorRevAbsorbed;
        uint256 seniorAbsorbed = 0;
        uint256 haircut = residual;
        if (address(transmuterSenior) != address(0) && residual > 0) {
            (uint256 absorbed, uint256 newResidual) = transmuterSenior.absorbFromSenior(asset, residual);
            seniorAbsorbed = absorbed;
            haircut = newResidual;
        }
        emit AuctionShortfallHandled(
            asset, shortfall, juniorRevAbsorbed, juniorAbsorbed, seniorRevAbsorbed, seniorAbsorbed, haircut
        );
    }

    // -----------------------------------------------------------------
    // USDC blacklist isolation — custody + extraction (net-new)
    // PORT NOTE: net-new, no Quint parity. See specs/verbose for design.
    // -----------------------------------------------------------------

    /// @notice Lazily deploy (and return) the per-position custody clone.
    /// @dev    EIP-1167 minimal proxy via OZ `Clones`; init pattern is used
    ///         because a clone cannot run a constructor.
    ///
    ///         NO DENOM ARGUMENT ON PURPOSE: the clone is denom-agnostic — one
    ///         instance holds EVERY custodied denom the position owns, and
    ///         learns which ERC20s those are from the `pullIn` calls made
    ///         against it. That is what removes the old single-token binding
    ///         (`initialize(cdp, usdc)`), which was the reason only one asset
    ///         could ever be isolated system-wide.
    ///
    ///         RECYCLER-FIRST: when `Collateral` has been wired as the clone
    ///         factory (`Collateral.wireCustody`, asserted at deploy) this
    ///         delegates to {Collateral.acquireClone}, which re-issues a drained
    ///         clone off the free-list before minting a fresh one. EIP-6780
    ///         makes a clone impossible to destroy, so recycling is the only way
    ///         to stop closed positions from ratcheting contract count forever.
    ///
    ///         LOCAL-MINT FALLBACK: when the factory is NOT wired the old
    ///         `Clones.clone(usdcCustodyImpl)` path still runs. That keeps every
    ///         deployment and fixture that only ever called `setUsdcCustodyImpl`
    ///         working unchanged — custody must never depend on a second wiring
    ///         step that an existing deployment never performed.
    function _custodyFor(uint256 positionId) internal returns (IPositionCustody) {
        address clone = custodyOf[positionId];
        if (clone == address(0)) {
            clone = _mintOrRecycleClone(positionId);
            custodyOf[positionId] = clone;
            emit UsdcCustodyDeployed(positionId, clone);
        }
        return IPositionCustody(clone);
    }

    /// @notice Obtain a clone for `positionId` — recycled off `Collateral`'s
    ///         free-list when the factory is wired, freshly minted otherwise.
    ///         Does NOT touch `custodyOf`; the caller records the binding.
    /// @dev    The wiring probe is `collateral.custodyCdp() == address(this)`
    ///         rather than a stored flag so there is exactly ONE source of truth
    ///         (Collateral's own create-once wiring) and no way for the two
    ///         organs to disagree about who may acquire clones.
    function _mintOrRecycleClone(uint256 positionId) internal returns (address clone) {
        if (address(collateral) != address(0) && collateral.custodyCdp() == address(this)) {
            return collateral.acquireClone(positionId);
        }
        if (usdcCustodyImpl == address(0)) revert CustodyImplUnset();
        clone = Clones.clone(usdcCustodyImpl);
        IPositionCustody(clone).initialize(address(this));
    }

    /// @notice Can {_mintOrRecycleClone} produce a clone at all? Mirrors that
    ///         function's own precondition exactly: either the recycler is
    ///         wired to THIS CDP, or a local implementation is set.
    /// @dev    Read by {_reconcileCustody}'s promote branch only, so the
    ///         `custodyCdp()` staticcall is paid on a rare path, never in the
    ///         14 {isCustodiedDenom} read sites. The `usdcCustodyImpl` check
    ///         comes first because it is a plain storage read and short-cuts
    ///         the external call in the production configuration.
    function _custodyMintable() internal view returns (bool) {
        if (usdcCustodyImpl != address(0)) return true;
        return address(collateral) != address(0) && collateral.custodyCdp() == address(this);
    }

    /// @notice Return `positionId`'s drained clone to `Collateral`'s free-list,
    ///         if the factory is wired. No-op otherwise (a locally-minted clone
    ///         simply goes out of circulation — there is no list to hold it).
    /// @dev    NEVER called on a DETACHED clone: detach hands the clone to an
    ///         auction winner, and re-issuing it would give a future position an
    ///         address whose funds someone else owns. The blacklist paths
    ///         `detach()` + `delete custodyOf` instead of releasing.
    function _releaseClone(uint256 positionId, address clone) internal {
        if (clone == address(0)) return;
        if (address(collateral) != address(0) && collateral.custodyCdp() == address(this)) {
            collateral.releaseClone(positionId, clone);
        }
    }

    /// @notice True when ANY CUSTODIED denom the position holds reads as frozen
    ///         for it. The demote gate.
    /// @dev    Narrower than {isPositionCollateralFrozen} ON PURPOSE: that one
    ///         also reports a freeze on a POOLED denom, whose holder is this
    ///         contract. A frozen shared pool is a system-wide event and must
    ///         not, by itself, pin one position's clone in place — the only
    ///         thing that blocks a demote is a freeze on the CLONE, because
    ///         that is what makes {PositionCustody.sweepTo} impossible.
    function _isCloneFrozenAnyCustodied(uint256 positionId) internal view returns (bool) {
        CdpInternal.CAsset[] storage cs = _positions[positionId].collateral_assets;
        uint256 n = cs.length;
        for (uint256 i = 0; i < n; ++i) {
            bytes32 d = cs[i].asset_denom;
            if (isCustodiedDenom(d) && _isFrozenFor(positionId, d)) return true;
        }
        return false;
    }

    /// @notice Reconcile a position's PHYSICAL custody against the isolation
    ///         floor. PROMOTES a pooled position into its own clone — migrating
    ///         every custodied denom it already holds — once its collateral
    ///         value reaches `CUSTODY_VALUE_FLOOR`; DEMOTES it back into the
    ///         shared pool once value falls below that same floor.
    /// @dev    PHYSICAL-ONLY: no position accounting changes here — not
    ///         `collateral_assets`, not `collateralRateAssurance`, not supply
    ///         caps. Only WHERE the tokens sit changes. That is what makes it
    ///         safe to run mid-flow, before the rate-alignment and solvency
    ///         asserts.
    ///
    ///         ACTION-TIME ONLY: called from deposit / withdraw / close / the
    ///         `ensureUsdcCustody` trigger. Pure PRICE DRIFT never moves
    ///         custody — there is no keeper who can force a promote or demote
    ///         by waiting for the oracle to tick, so custody can never be
    ///         shuffled underneath a position that is not being touched.
    ///
    ///         NO HYSTERESIS BAND (owner-approved): the threshold is exactly
    ///         `CUSTODY_VALUE_FLOOR` in BOTH directions. A band would be the
    ///         usual anti-churn device, but churn is already bounded — each
    ///         flip costs the actor a full deposit/withdraw, and the free-list
    ///         makes a re-promote reuse the same clone rather than mint.
    ///
    ///         THE DEMOTE IS NOT THE CLOSED DENOM-LEVEL HAZARD, and the two
    ///         are easy to confuse. {isCustodiedDenom} is now MONOTONIC, so no
    ///         DENOM ever stops being custodied. A POSITION still does: below
    ///         `CUSTODY_VALUE_FLOOR` the demote branch below sweeps the clone
    ///         and `delete custodyOf[positionId]`, so `wClone` /
    ///         `custodyClone` becomes `address(0)` and later payouts take the
    ///         POOL leg. That is safe because the sweep MOVES THE FUNDS FIRST
    ///         and the ordering runs the right way round:
    ///           - On the withdraw/close that TRIGGERS the demote, STEP 3 /
    ///             STEP 6 still sees a non-zero `custodyOf` and pays out of the
    ///             clone; only afterwards does STEP 3.5 / STEP 6.5 sweep the
    ///             remainder into the pool and clear the pointer.
    ///           - On every LATER withdraw/close the pointer is already zero
    ///             AND the funds are already pooled, so the pool leg pays from
    ///             where the tokens actually are.
    ///         `sweepTo(address(this))` precedes `delete custodyOf[...]`
    ///         unconditionally in the demote branch, so there is no window in
    ///         which the pointer is clear while the funds are still in the
    ///         clone. The deleted `setCustodyExempt` was dangerous precisely
    ///         because it inverted that: it cleared the ROUTE without moving
    ///         the funds.
    ///
    ///         DEMOTE IS SKIPPED WHEN THE CLONE IS FROZEN: a blacklisted clone
    ///         cannot be swept (every `safeTransfer` out of it reverts), so a
    ///         demote attempt would revert the user's whole withdraw/close and
    ///         wedge the position. Such a clone is left in place for the
    ///         blacklist-auction path, which is the mechanism designed to
    ///         resolve it.
    ///
    ///         FEE-ON-TRANSFER CAVEAT (inherited from the pooled path): the
    ///         promote migrates the RECORDED amount, and `syncIn` credits only
    ///         what lands, so a skimming token leaves the clone holding
    ///         fractionally less than the position's recorded collateral. The
    ///         pooled path has the same shortfall for the same reason; the
    ///         floor does not introduce it.
    function _reconcileCustody(uint256 positionId, StoredPosition storage p) internal {
        address clone = custodyOf[positionId];
        bool isolated = clone != address(0);
        bool holdsCustodied = _custodiedDenomIn(p) != bytes32(0);

        bool wantIsolated;
        if (holdsCustodied) {
            // REMEDIATION (custody-oracle-outage): unavailable valuation is
            // not evidence of a below-floor position. Keep the tolerant
            // rate-engine `_resolvePricesView` fallback out of custody moves.
            if (address(oracle).code.length == 0) return;
            uint256 count = p.collateral_assets.length;
            uint256[] memory prices = new uint256[](count);
            for (uint256 i = 0; i < count; ++i) {
                bytes32 denom = p.collateral_assets[i].asset_denom;
                if (!_isPriceSafeView(denom)) return;
                try oracle.getPrice(denom) returns (uint256 px, uint256) {
                    prices[i] = px;
                } catch {
                    return;
                }
            }
            uint256 cv = CdpInternal.collateralValue(_loadMemPosition(p), prices);
            wantIsolated = cv >= MembraneDeploymentDefaults.CUSTODY_VALUE_FLOOR;
        }

        if (wantIsolated && !isolated) {
            // PROMOTE. Acquire a clone (recycled off `Collateral`'s free-list
            // when wired, else freshly minted) and migrate EVERY custodied
            // denom the position already holds out of the shared pool into it.
            // Migrating the PRE-EXISTING balance is the whole point: the funds
            // that accumulated below the floor are exactly what now needs
            // isolating, and leaving them pooled would defeat the design.
            //
            // Raw-transfer then `syncIn` (rather than `pullIn`) because the
            // funds move from THIS contract's own pool, where no allowance
            // exists; `syncIn` credits the balance delta that actually landed.
            //
            // REMEDIATION (custody-unmintable), added 2026-09-18 with
            // default-on custody: if there is NO clone source at all, stay
            // POOLED instead of reverting. Before the inversion this branch was
            // only reachable for a denom the owner had explicitly registered,
            // so `CustodyImplUnset` out of `_mintOrRecycleClone` was a loud
            // config error on a path nobody was using. Default-on makes the
            // branch reachable for EVERY wired denom, which would turn a
            // missing custody wire into a hard revert on deposit / withdraw /
            // close — a brick on the capital path caused by the absence of
            // config. Falling back to pooled lands in the sub-floor pooled
            // state, which is already specified, already tested and already
            // freezable + auctionable (owner ruling 2026-08-27). Production
            // never reaches it: `_assertConformance` makes an unset
            // `usdcCustodyImpl` DEPLOY-FATAL
            // (`script/DeployFullSystem.s.sol`). Same stance as the
            // `REMEDIATION (custody-oracle-outage)` bail above — when custody
            // cannot be moved safely, do not move it.
            if (!_custodyMintable()) return;
            address cloneAddr = _mintOrRecycleClone(positionId);
            custodyOf[positionId] = cloneAddr;
            emit UsdcCustodyDeployed(positionId, cloneAddr);
            IPositionCustody c = IPositionCustody(cloneAddr);
            uint256 n = p.collateral_assets.length;
            for (uint256 i = 0; i < n; ++i) {
                bytes32 d = p.collateral_assets[i].asset_denom;
                if (!isCustodiedDenom(d)) continue;
                uint256 amt = p.collateral_assets[i].asset_amount;
                if (amt == 0) continue;
                IERC20 tok = assetToken[d];
                if (address(tok) == address(0)) continue;
                Tokenfactory.send(tok, cloneAddr, amt);
                c.syncIn(address(tok));
            }
        } else if (!wantIsolated && isolated) {
            // DEMOTE. Fold the clone's balances back into the shared pool and
            // return it to the free-list. Skipped outright for a frozen clone
            // (see the dev note above).
            if (_isCloneFrozenAnyCustodied(positionId)) return;
            IPositionCustody(clone).sweepTo(address(this));
            delete custodyOf[positionId];
            _releaseClone(positionId, clone);
        }
    }

    /// @notice Per-(position, denom) freeze verdict — the union of BOTH
    ///         detection sources:
    ///         1. the live {AssetFreezeList} selector probe (Circle/Tether
    ///            ABIs) on the address actually holding the funds — the
    ///            position's clone for a custodied denom, this contract for a
    ///            pooled one;
    ///         2. the recorded {observedFrozen} flag, written only when a real
    ///            seizure transfer failed inside an engine-gated liquidation
    ///            (covers issuers with unknown freeze-list ABIs).
    function _isFrozenFor(uint256 positionId, bytes32 denom) internal view returns (bool) {
        if (denom == bytes32(0)) return false;
        if (observedFrozen[positionId][denom]) return true;
        // HOLDER DERIVATION — the position's own clone for a custodied denom,
        // this contract for a pooled one. NOTHING ELSE.
        //
        // NO POOLED FALLBACK FOR A CUSTODIED DENOM (owner ruling 2026-09-19).
        // A working-tree change briefly added `if (holder == address(0)) holder
        // = address(this);` here, on the theory that a sub-floor position's
        // custodied collateral physically sits in the shared pool and should
        // therefore be probed there. The owner ruled that out, and the ruling
        // is the safety property:
        //   - A pooled verdict is a SHARED verdict. One issuer action against
        //     the CDP's own address would flip EVERY sub-floor position to
        //     frozen — and therefore auctionable at up to 99% off — in a single
        //     transaction. See `test/CustodyFloorRecycling.t.sol`
        //     (`test_Custody_SubFloorStaysPooled_BlacklistNoOp`), which encodes
        //     exactly that refusal.
        //   - The gap the fallback was closing is not a gap that matters.
        //     `CUSTODY_VALUE_FLOOR` ($5) sits deliberately BELOW
        //     `DEBT_MINIMUM` (library default 100e18; the shipped deploy wires 20e18 -- either way far above the $5 floor), so a position carrying ANY debt is
        //     always ABOVE THE FLOOR. Only never-borrowed dust is ever pooled
        //     by the floor, and dust carrying no debt is not liquidatable in
        //     the first place — there is nothing for a freeze verdict on it to
        //     enable.
        //
        //     PRECISION (corrected 2026-09-19): "above the floor" is NOT the
        //     same as "always isolated in its own clone", which is how this
        //     note, {NoProbeHolder} and CU-6 all used to put it. ONE path
        //     leaves a debt-carrying, above-floor position POOLED:
        //     {extractFrozenCollateral} STEP 3 hands the clone to the auction
        //     winner and `delete custodyOf[positionId]`, and the position stays
        //     pointer-less until its next deposit/withdraw/close runs
        //     {_reconcileCustody} and re-promotes it. WHY THE OUTCOME IS STILL
        //     BENIGN, and why the ruling is untouched: in that window the
        //     position's healthy balances are in the SHARED POOL but its
        //     custodied denoms still read `custodyOf == address(0)` here, which
        //     `AssetFreezeList.isFrozen` short-circuits to `false` — so the
        //     window cannot produce a freeze verdict at all, let alone a shared
        //     one. The invariant that actually holds is "no custodied denom is
        //     ever probed against the shared pool", which is what this
        //     derivation enforces directly; "always isolated" was a convenient
        //     over-statement of it and is now false as literally written.
        //   - If that case ever did become reachable, the remedy is ordinary
        //     individual liquidation, not a pooled verdict standing in for a
        //     per-position one.
        // So a custodied denom on a clone-less position reads `address(0)`,
        // which `AssetFreezeList.isFrozen` short-circuits to `false`. That is
        // the intended answer, not an oversight.
        address holder = isCustodiedDenom(denom) ? custodyOf[positionId] : address(this);
        return AssetFreezeList.isFrozen(address(assetToken[denom]), holder);
    }

    /// @notice True when `positionId`'s custody clone is frozen for `denom`.
    function isCloneBlacklisted(uint256 positionId, bytes32 denom) public view returns (bool) {
        return _isFrozenFor(positionId, denom);
    }

    /// @notice KEEPER LEVER (owner ruling 2026-08-27) — permissionlessly run a
    ///         blacklist check against `positionId`'s holding of `denom` and
    ///         RECORD the verdict, so a position whose funds the issuer has
    ///         valued at zero can be liquidated EARLY instead of waiting for a
    ///         liquidation that can never start.
    /// @dev    WHAT WAS ACTUALLY BROKEN: valuation, not detection — {_isFrozenFor}
    ///         already zeroes a frozen entry's price ({_liquidationPrices}),
    ///         which makes the position instantly insolvent, so for a
    ///         Circle/Tether-ABI asset the LIVE probe already enabled early
    ///         liquidation with no prior seizure. The hole was UNKNOWN-ABI
    ///         tokens: `observedFrozen` could only be planted by a seizure
    ///         inside `LiquidationEngine`, reachable only through
    ///         {liquidate}, which first demands insolvency at FULL oracle
    ///         price. Chicken-and-egg — the position could never be liquidated
    ///         early, so the freeze could never be recorded, so it could never
    ///         be liquidated early. This breaks the cycle at the DETECTION end.
    ///
    ///         DELIBERATELY NOT A LIQUIDATION-GATE BYPASS. The `insolvent`
    ///         precondition in {liquidate} is untouched. All this does is write
    ///         the flag; the existing zeroed-price path then makes the position
    ///         insolvent on its own. Widening the liquidation gate would have
    ///         been the larger and far more dangerous change.
    ///
    ///         THEFT MODEL — see {SeizureTransfer.probeSelf} for the guard
    ///         stack this inherits (no recipient argument at all, gas floor
    ///         before and after, non-zero balance required, 1-wei self-transfer
    ///         that moves nothing). The gates added HERE are the ones the
    ///         library cannot see:
    ///           - the position must EXIST and must actually hold `denom`, so
    ///             the lever cannot be aimed at an arbitrary pair;
    ///           - the probe runs against the real holder for that denom — the
    ///             position's own clone when custodied, this contract when
    ///             pooled — never an address the caller supplies;
    ///           - the write goes through {_markObservedFrozen}, the same
    ///             single writer the engine uses, so the flag's meaning is
    ///             identical however it was earned.
    ///
    ///         SYMMETRIC BY DESIGN: a probe that SUCCEEDS clears a stale
    ///         `observedFrozen`. Clearing only ever narrows auctionability, so
    ///         it needs no gate, and it gives a mistakenly-frozen position a
    ///         recovery that is cheaper than the withdraw-path self-heal — the
    ///         owner can then cancel the auction via
    ///         `Auction.cancelBlacklistAuction`.
    ///
    ///         GAS: the Circle/Tether leg is a plain staticcall. Only the
    ///         unknown-ABI leg inherits `SEIZE_GAS_FLOOR` (400k, checked before
    ///         AND after), so a "cheap check" stays cheap for every asset that
    ///         publishes a freeze list, and the expensive path is exactly the
    ///         one where the transfer attempt IS the only available evidence.
    function probeFrozen(uint256 positionId, bytes32 denom) external nonReentrant returns (bool frozen) {
        StoredPosition storage p = _positions[positionId];
        if (!p.exists) revert PositionNotFound(positionId);

        bool holdsDenom = false;
        uint256 n = p.collateral_assets.length;
        for (uint256 i = 0; i < n; ++i) {
            if (p.collateral_assets[i].asset_denom == denom) {
                holdsDenom = true;
                break;
            }
        }
        if (!holdsDenom) revert DenomNotPositionCollateral(positionId, denom);

        IERC20 token = assetToken[denom];
        if (address(token) == address(0)) revert DenomNotPositionCollateral(positionId, denom);

        // SAME HOLDER DERIVATION AS {_isFrozenFor}, and it must stay in
        // lockstep with it: the position's own clone for a custodied denom,
        // this contract for a pooled one — and NO pooled fallback in between.
        //
        // `NoProbeHolder` RESTORED 2026-09-19 (owner ruling). A working-tree
        // change had this branch probe the shared pool when a custodied denom's
        // position owned no clone. That is a SHARED verdict standing in for a
        // per-position one: one issuer action against the CDP's address would
        // have marked `observedFrozen` on every sub-floor position a keeper
        // cared to name, flipping them all to auctionable at once. Refusing is
        // correct, and it costs almost nothing real — `CUSTODY_VALUE_FLOOR`
        // ($5) sits
        // below `DEBT_MINIMUM` (library default 100e18; the shipped deploy wires 20e18 -- either way far above the $5 floor), so only never-borrowed, non-
        // liquidatable dust can be in this state BY THE FLOOR.
        //
        // The one OTHER way to be clone-less is a debt-carrying position
        // between a blacklist-auction settlement (which detaches the clone and
        // clears `custodyOf`) and its next deposit/withdraw/close, which
        // re-promotes it. `NoProbeHolder` in that window is a temporary refusal
        // of the KEEPER LEVER, not a hole: the position's balances are pooled,
        // so there is no per-position holder to ask, and one touch restores the
        // clone. Recorded because the blanket "only dust is ever pooled" form
        // of this note is no longer literally true. See {_isFrozenFor}.
        if (isCustodiedDenom(denom)) {
            address clone = custodyOf[positionId];
            if (clone == address(0)) revert NoProbeHolder(positionId, denom);
            frozen = IPositionCustody(clone).probeSelfFrozen(address(token));
        } else {
            // Pooled denom: the holder IS this contract, so the probe runs
            // inline. This leg is now reachable only for a denom with no wired
            // ERC20, which the `assetToken == 0` check above already rejects —
            // it is kept because {isCustodiedDenom} is a predicate, not a
            // constant, and this function must not encode an assumption about
            // its value.
            frozen = SeizureTransfer.probeSelf(token);
        }

        if (frozen) {
            _markObservedFrozen(positionId, denom, 0);
        } else if (observedFrozen[positionId][denom]) {
            delete observedFrozen[positionId][denom];
            emit CollateralFreezeCleared(positionId, denom);
        }
    }

    /// @notice True when ANY collateral entry of `positionId` is frozen
    ///         (live probe OR engine-observed). The aggregate gate the
    ///         blacklist-auction pipeline consumes.
    function isPositionCollateralFrozen(uint256 positionId) public view returns (bool) {
        (bool f,) = _frozenCollateralIdx(positionId);
        return f;
    }

    /// @notice LEGACY NAME shim for {isPositionCollateralFrozen} — kept
    ///         because several harnesses read it; the auction now calls the
    ///         generic name.
    function isUsdcCloneBlacklisted(uint256 positionId) external view returns (bool) {
        return isPositionCollateralFrozen(positionId);
    }

    /// @notice (frozen?, collateral index) for the FIRST collateral entry the
    ///         position holds that is frozen for it (probe or observed).
    function _frozenCollateralIdx(uint256 positionId) internal view returns (bool frozen, uint256 idx) {
        CdpInternal.CAsset[] storage cs = _positions[positionId].collateral_assets;
        uint256 n = cs.length;
        for (uint256 i = 0; i < n; ++i) {
            if (_isFrozenFor(positionId, cs[i].asset_denom)) return (true, i);
        }
        return (false, 0);
    }

    /// @notice Is `denom` routed to per-position custody clones rather than the
    ///         shared pool? DEFAULT-ON with NO EXCEPTIONS (owner ruling
    ///         2026-09-18): yes, iff it has a wired ERC20.
    /// @dev    SIGNATURE-COMPATIBLE REPLACEMENT for the former public mapping
    ///         `mapping(bytes32 => bool) public isCustodiedDenom` — the
    ///         auto-generated getter had this exact selector, so the external
    ///         ABI and every internal read site are unchanged.
    ///
    ///         THE `assetToken != address(0)` CONJUNCT IS LOAD-BEARING, twice
    ///         over:
    ///         1. It preserves exactly what the deleted `CustodyConfigInvalid`
    ///            guard protected. A denom with no wired ERC20 has nothing to
    ///            custody, and {_isFrozenFor} / {probeFrozen} would otherwise
    ///            reach for a token at `address(0)`.
    ///         2. It is what makes AUTONOMOUSLY-ONBOARDED assets custodied
    ///            with no owner in existence: `LtvDisco._bootstrapAsset` STEP
    ///            BA-7 calls `Cdp.setAssetToken` (`LtvDisco.sol:3151`), so the
    ///            conjunct flips to true at the same moment the asset becomes
    ///            depositable. That is the whole point of the ruling — the old
    ///            opt-in mapping had ONE writer, `onlyOwner`, with no timelock
    ///            field, so a post-renounce asset could never be custodied.
    ///
    ///         MONOTONIC (and this is a SAFETY property, not a nicety). With
    ///         the exemption lever deleted the predicate is a single conjunct
    ///         over `assetToken`, whose ONLY writer is {setAssetToken}
    ///         (`Cdp.sol:1079`) — create-once, reverting
    ///         `AssetTokenAlreadyWired` when the slot is already non-zero
    ///         (`:1081`). There is no `delete`, no second writer, no
    ///         assembly/`sstore`, no `delegatecall`/`fallback` and no
    ///         initializer touching that slot, and the single cross-organ
    ///         caller (`LtvDisco.sol:3151`) goes through the same guard. So
    ///         `isCustodiedDenom(d)` can only ever go false → true, once.
    ///         That closes the STEP-3-before-STEP-3.5 hazard by construction:
    ///         `withdraw` (STEP 3, `:1665`) and `closePosition` (STEP 6,
    ///         `:2641`) choose the payout source from this predicate BEFORE
    ///         {_reconcileCustody} runs (STEP 3.5 `:1688` / STEP 6.5 `:2659`),
    ///         so a true → false flip on a denom
    ///         positions still held in clones would have paid out of the
    ///         SHARED POOL while the funds sat in the clone. Nothing can
    ///         produce that flip now. (Distinct from the per-POSITION demote,
    ///         which is still live and is safe — see {_reconcileCustody}.)
    function isCustodiedDenom(bytes32 denom) public view returns (bool) {
        return address(assetToken[denom]) != address(0);
    }

    /// @notice The first denom in `p`'s collateral list that is custodied, or
    ///         `bytes32(0)` when it holds none.
    function _custodiedDenomIn(StoredPosition storage p) internal view returns (bytes32) {
        uint256 n = p.collateral_assets.length;
        for (uint256 i = 0; i < n; ++i) {
            bytes32 d = p.collateral_assets[i].asset_denom;
            if (isCustodiedDenom(d)) return d;
        }
        return bytes32(0);
    }

    /// @notice Auction quote: the clone, the CDT-denominated face value of the
    ///         auction lot, and the owner (default `sendExcessTo`).
    /// @dev    THE LOT IS THE FROZEN ENTRIES ONLY (owner ruling 2026-09-19).
    ///         It used to be the WHOLE CLONE — every custodied entry the
    ///         position held, frozen or not — because settlement detached the
    ///         clone with everything in it. Under default-on custody that
    ///         became indefensible: ONE frozen denom would put the position's
    ///         ENTIRE basket on a permissionless auction block at up to 99%
    ///         off (SCA-L6). So the quote now prices only what the issuer
    ///         actually froze, and {extractFrozenCollateral} EVACUATES the
    ///         healthy custodied balances out of the clone before handing the
    ///         container over. Quote and lot are therefore the same set.
    ///
    ///         THE PREDICATE IS {_isFrozenFor}, which is the union of the live
    ///         issuer probe AND the recorded `observedFrozen` flag. Including
    ///         `observedFrozen` is deliberate and load-bearing in two ways:
    ///           - It is the SAME predicate {extractFrozenCollateral} uses to
    ///             decide what to evacuate and what to remove, and the same one
    ///             {routeFrozenToBadDebt} and {_liquidationPrices} use. A quote
    ///             narrower than the delivery would sell a winner a basket that
    ///             is not the basket they get — precisely the defect class this
    ///             change closes.
    ///           - It is the ONLY detection available for an unknown-ABI issuer
    ///             (the whole reason {probeFrozen} exists). Excluding it would
    ///             make unknown-ABI frozen collateral permanently unauctionable
    ///             and re-open the PHASE-C hole.
    ///         `observedFrozen` is sticky, so a stale flag could in principle
    ///         price a since-unfrozen entry into the lot; that is bounded by
    ///         two permissionless cures that already exist — {probeFrozen}
    ///         clears a stale flag symmetrically, and `withdraw` clears it on
    ///         the self-heal path — plus the owner's
    ///         `Auction.cancelBlacklistAuction`.
    ///
    ///         Each entry is capped at the clone's LIVE balance, so a balance
    ///         the issuer destroyed outright (Tether `destroyBlackFunds`)
    ///         quotes 0 and a fully-destroyed lot fails auction start with
    ///         `NothingToAuction`. Oracle-valuing the lot also fixes the former
    ///         raw-unit quote, which mispriced any non-18-decimal or non-$1
    ///         custodied denom.
    ///
    ///         UNKNOWN IS NOT ZERO (2026-09-19). {_resolvePricesView} maps
    ///         "cannot price this" to 0 — a tripped oracle circuit breaker, an
    ///         unsafe/stale feed, a missing route, a reverting adapter and an
    ///         unset oracle ALL land on the same 0 as a genuinely worthless
    ///         asset. `faceValue` alone therefore cannot distinguish a lot that
    ///         is worth nothing from a lot nobody can currently value, and the
    ///         difference is a capital-loss surface on the consumer side: the
    ///         DELIVERED set does not shrink when a feed degrades, so a
    ///         degraded entry that silently contributes 0 is an entry the
    ///         winner receives for free. `fullyPriced` is the discriminator.
    ///         Fixing any single route (breaker, staleness, adapter) would not
    ///         be the fix — they all collapse to the same 0 here, so the
    ///         signal has to be raised once, at the accumulation site, and
    ///         acted on by the caller (`Auction._effectiveFrozenFace`).
    /// @return clone         The position's custody clone (`address(0)` ⇒ pooled).
    /// @return faceValue     CDT-denominated oracle value of the frozen lot.
    /// @return positionOwner Position owner; the default `sendExcessTo`.
    /// @return fullyPriced   TRUE iff every frozen entry that carries a
    ///                       non-zero deliverable amount also resolved to a
    ///                       non-zero oracle price. FALSE ⇒ `faceValue` is a
    ///                       LOWER BOUND, not a valuation, and must not be used
    ///                       to reduce a charge. An entry whose deliverable
    ///                       amount is 0 (balance destroyed outright) does NOT
    ///                       clear the flag: it delivers nothing, so pricing it
    ///                       at 0 is correct rather than unknown.
    function quoteFrozenAuction(uint256 positionId)
        external
        view
        returns (address clone, uint256 faceValue, address positionOwner, bool fullyPriced)
    {
        StoredPosition storage p = _positions[positionId];
        clone = custodyOf[positionId];
        positionOwner = p.owner;
        // A pooled position has an empty lot: nothing is counted, so nothing is
        // unpriced. `true` here is "no unknowns", not "priced at zero".
        if (clone == address(0)) return (clone, 0, positionOwner, true);
        fullyPriced = true;
        uint256[] memory prices = _resolvePricesView(p);
        uint256 n = p.collateral_assets.length;
        for (uint256 i = 0; i < n && i < prices.length; ++i) {
            CdpInternal.CAsset storage c = p.collateral_assets[i];
            bytes32 d = c.asset_denom;
            if (!isCustodiedDenom(d)) continue;
            // FROZEN-ONLY LOT. A healthy custodied entry is not for sale: it
            // stays with the position and is evacuated back into the pool at
            // settlement.
            if (!_isFrozenFor(positionId, d)) continue;
            uint256 amt = c.asset_amount;
            uint256 live = IPositionCustody(clone).balance(address(assetToken[d]));
            if (live < amt) amt = live;
            if (amt == 0) continue;
            // UNKNOWN, NOT ZERO: this entry IS deliverable (amt > 0) and the
            // oracle refused to value it. Counting 0 would understate the lot;
            // raise the flag and let the consumer refuse the number.
            if (prices[i] == 0) {
                fullyPriced = false;
                continue;
            }
            faceValue += MembraneMath.mulRatio(prices[i], amt, MembraneConstants.DECIMAL_FRACTIONAL);
        }
    }

    /// @notice LIFO-drain `amount` of debt off `p` (pending_interest, then
    ///         rate_segments, then peg_rate_segments). Mirrors `repay` STEP 3.
    function _drainPositionDebt(StoredPosition storage p, uint256 amount)
        internal
        returns (uint256 principalDrained)
    {
        uint256 remaining = amount;
        // LEDGER PARITY: this interest slice was booked into
        // `Debt.basket.pending_revenue` by `recordAccruedInterest`. It is
        // being retired here by a settlement drain, so settle it or the basket
        // ledger stays permanently inflated (nothing mints it any more).
        uint256 interestDrained = p.pending_interest >= remaining ? remaining : p.pending_interest;
        if (p.pending_interest >= remaining) {
            p.pending_interest -= remaining;
            remaining = 0;
        } else {
            remaining -= p.pending_interest;
            p.pending_interest = 0;
        }
        if (interestDrained > 0 && address(debtContract) != address(0)) {
            debtContract.settleRevenue(interestDrained);
        }
        // H1: `remaining` after draining pending_interest is the principal
        // portion — the amount by which the system ledgers should decrease.
        principalDrained = remaining;
        for (uint256 i = p.rate_segments.length; i > 0 && remaining > 0; --i) {
            CdpInternal.RateSegment storage seg = p.rate_segments[i - 1];
            if (seg.amount >= remaining) {
                seg.amount -= remaining;
                remaining = 0;
                if (seg.amount == 0) p.rate_segments.pop();
            } else {
                remaining -= seg.amount;
                p.rate_segments.pop();
            }
        }
        for (uint256 i = p.peg_rate_segments.length; i > 0 && remaining > 0; --i) {
            CdpInternal.RateSegment storage pseg = p.peg_rate_segments[i - 1];
            if (pseg.amount >= remaining) {
                pseg.amount -= remaining;
                remaining = 0;
                if (pseg.amount == 0) p.peg_rate_segments.pop();
            } else {
                remaining -= pseg.amount;
                p.peg_rate_segments.pop();
            }
        }
    }

    /// @notice Remove every FROZEN custodied `CAsset` from a position and
    ///         reverse its active-collateral accounting (rate-assurance +
    ///         supply cap). Returns the total amount removed. Idempotent.
    /// @dev    FROZEN-ONLY (owner ruling 2026-09-19). This was
    ///         `_removeUsdcCollateral`, which removed EVERY custodied entry
    ///         because the auction lot was the whole clone. With the lot
    ///         narrowed to the frozen entries (see {quoteFrozenAuction}), the
    ///         healthy custodied entries must SURVIVE on the position — they
    ///         were never sold and their tokens are evacuated back into the
    ///         shared pool by the caller. Renamed rather than given a
    ///         `frozenOnly` flag: there is exactly ONE call site
    ///         ({extractFrozenCollateral}), so a mode parameter would be dead
    ///         configuration paying permanent bytecode on a contract already
    ///         over EIP-170, and the name now states the contract instead of
    ///         hiding it behind a boolean.
    ///
    ///         SAME PREDICATE AS THE QUOTE — {_isFrozenFor}, probe ∪
    ///         `observedFrozen`. The set removed here must equal the set priced
    ///         by {quoteFrozenAuction} and the set left in the clone by the
    ///         caller's evacuation, or the winner pays for one basket and
    ///         receives another.
    ///
    ///         WALKS THE POSITION'S OWN LIST, not a global denom enumeration
    ///         (changed 2026-09-18 with default-on custody). The old shape
    ///         iterated the `custodiedDenoms` array that {setCustodiedDenom}
    ///         maintained by push/pop; under default-on there is no registry
    ///         to enumerate — every wired denom is custodied — so the only
    ///         bounded source of truth is `p.collateral_assets`. It is also
    ///         strictly cheaper: a position holds at most
    ///         MAX_COLLATERAL_ASSETS = 9 entries, where the global list could
    ///         be arbitrarily long and mostly irrelevant to this position.
    ///
    ///         BACK-TO-FRONT because {_removeCustodiedCollateral} splices via
    ///         {_spliceCollateralEntry} (swap-with-last then pop). Walking
    ///         downward means every index above the one being removed has
    ///         already been inspected, so the entry swapped down into the hole
    ///         is never one we still needed to visit.
    ///
    ///         CLEARS `observedFrozen` AS EACH ENTRY LEAVES (2026-09-19). The
    ///         flag is per-(position, denom) and STICKY, and {_isFrozenFor}
    ///         short-circuits on it BEFORE it derives a holder — so a flag left
    ///         behind on a denom the position no longer holds is a freeze
    ///         verdict with no live evidence behind it anywhere. The moment the
    ///         position re-deposits that denom it reads FROZEN, which makes it
    ///         instantly auctionable on a basket nobody has frozen. Before the
    ///         frozen-only lot this was hard to reach: a sold position kept no
    ///         custodied entries and usually no position worth re-funding. Now
    ///         "the position survives the sale and re-deposits" is the NORMAL
    ///         case, so the stale flag would be manufactured on every sale.
    ///         The other two clear sites — `withdraw`'s self-heal and
    ///         {probeFrozen}'s symmetric clear — both require the denom to
    ///         still be on the position, so neither covers this.
    ///
    ///         CLEARED AFTER THE REMOVAL, never before: {_isFrozenFor} is the
    ///         predicate selecting what to remove, so clearing first would
    ///         un-select the entry it was about to take.
    function _removeFrozenCustodiedCollateral(StoredPosition storage p, uint256 positionId)
        internal
        returns (uint256 frozenAmount)
    {
        for (uint256 i = p.collateral_assets.length; i > 0; --i) {
            bytes32 d = p.collateral_assets[i - 1].asset_denom;
            if (!isCustodiedDenom(d)) continue;
            if (!_isFrozenFor(positionId, d)) continue;
            frozenAmount += _removeCustodiedCollateral(p, d);
            if (observedFrozen[positionId][d]) {
                delete observedFrozen[positionId][d];
                emit CollateralFreezeCleared(positionId, d);
            }
        }
    }

    /// @notice Remove one custodied denom's `CAsset` from a position and
    ///         reverse its active-collateral accounting. Idempotent.
    function _removeCustodiedCollateral(StoredPosition storage p, bytes32 denom)
        internal
        returns (uint256 amount)
    {
        uint256 idx = _findStoredCassetIdx(p, denom);
        if (idx == type(uint256).max) return 0;
        amount = p.collateral_assets[idx].asset_amount;
        collateralRateAssurance[denom] = CdpInternal.satSub(collateralRateAssurance[denom], amount);
        if (supplyCapIndex[denom] != 0) {
            SupplyCap storage sc = supplyCaps[supplyCapIndex[denom] - 1];
            sc.current = CdpInternal.satSub(sc.current, amount);
        }
        _spliceCollateralEntry(p, idx);
    }

    /// @notice T3 single-source-of-truth: aggregate outstanding minted CDT.
    ///         Was a stored field; now a view over the sole writer
    ///         `Debt.basket.cdt_minted`, NETTED of the genesis baseline so it is
    ///         POSITION-ONLY — identical to the pre-T3 field (`Σ borrow − Σ
    ///         retire`) and to the Rust `credit_asset.total_all_debt()`. This
    ///         keeps the fixed-rate aggregate cap and the differential
    ///         `credit_minted` view parity-correct even if `genesis > 0`
    ///         (production seeds `genesis == 0`, so it equals `cdt_minted`).
    ///         Same selector as the prior public getter, so external readers
    ///         (tests, invariants) are unchanged.
    function creditMinted() public view returns (uint256) {
        if (address(debtContract) == address(0)) return 0;
        return debtContract.positionDebtOutstanding();
    }

    /// @notice T3: the ONE write for a debt reduction — forwards to
    ///         `Debt.decreaseOutstanding` (sole writer of `cdt_minted`).
    ///         Guarded so an unwired `debtContract` (test stacks) is a no-op,
    ///         matching the borrow path (`mintBorrow` is likewise guarded).
    function _retireDebt(uint256 amount) internal {
        if (amount != 0 && address(debtContract) != address(0)) {
            debtContract.decreaseOutstanding(amount);
        }
    }

    /// @notice Collect the interest slice of a repayment as REAL revenue.
    ///         The CDT is already sitting in this contract (pulled from the
    ///         payer by the caller).
    /// @dev    Mirrors Rust `credit_burn_rev_msg`
    ///         (membrane-core contracts/cdp/src/positions.rs:3683-3812):
    ///         when `basket.distribute_revenue` is set the interest is sent
    ///         on to the revenue sink; when it is clear the whole repayment
    ///         is burned. Either way the basket ledger is drawn down by
    ///         `settleRevenue` (Rust decrements `pending_revenue` at :3783),
    ///         so `pending_revenue` tracks UNCOLLECTED interest only.
    /// @param  p            the position being repaid — its collateral mix
    ///                      drives the per-asset revenue attribution.
    /// @param  cdt          the CDT token handle.
    /// @param  interestPaid the interest slice, > 0.
    function _collectInterestRevenue(StoredPosition storage p, IERC20 cdt, uint256 interestPaid) internal {
        // [STEP CIR-0: fixed-over-floating excess (Q85, owner 2026-11-13:
        //          "if fixed is ever under floating, it all goes to the normal
        //          revenue distributor; if it's ever over, the excess goes to
        //          the guarantors"). The excess is a plain CDT transfer to the
        //          SET-ONCE module — no callback, so a module that reverts can
        //          never block a repayment. The rest of the payment is routed
        //          exactly as before. The basket ledger is drawn down by the
        //          WHOLE payment in CIR-3: it tracks what borrowers owe.]
        uint256 collected = interestPaid;
        {
            uint256 excess = _takeFixedRateExcess(p, interestPaid);
            if (excess > 0) {
                Tokenfactory.send(cdt, fixedRateModule, excess);
                emit FixedRateExcessPaid(p.position_id, excess);
                interestPaid -= excess;
            }
        }
        // [/STEP CIR-0]

        // [STEP CIR-1: read the governance switch off the basket]
        bool distribute = false;
        if (address(debtContract) != address(0)) {
            distribute = _readDebtBasket().distribute_revenue;
        }
        // [/STEP CIR-1]

        // [STEP CIR-2: route the CDT. Interest is retained as revenue even when
        //          the position has been stripped of ALL collateral (reachable
        //          via `extractFrozenUsdc`, not via `liquidate` — see the note
        //          in `_attributeRevenueByCollateral`), which falls back to the
        //          position's `borrowAsset` for the attribution key. Burning is
        //          the LAST resort only.]
        if (interestPaid == 0) {
            // The whole payment was fixed-rate excess: nothing left to route.
        } else if (distribute && address(revenueDistributor) != address(0)) {
            // LIVENESS (critical): a failing revenue sink must NEVER block a
            // repayment. A borrower who cannot repay gets liquidated, so the
            // downside of a hard revert here is far worse than losing one
            // epoch's revenue attribution. The send + per-asset attribution
            // run inside a self-call so they either BOTH land or BOTH revert
            // — otherwise a mid-loop failure would strand already-sent CDT at
            // the distributor with only partial attribution.
            //
            // This mirrors how the RevenueDistributor already treats its own
            // downstream sinks (`_creditTrancheRevenue` / `_creditDisco` both
            // try/catch and emit a diagnostic rather than revert).
            try this.forwardInterestRevenue(p.position_id, interestPaid) {
                // delivered + attributed
            } catch {
                Tokenfactory.burn(cdt, address(this), interestPaid);
                emit InterestRevenueForwardFailed(p.position_id, interestPaid);
            }
        } else {
            // Rust's `!distribute_revenue` branch burns the full repayment.
            Tokenfactory.burn(cdt, address(this), interestPaid);
        }
        // [/STEP CIR-2]

        // [STEP CIR-3: draw the basket ledger down by what was collected]
        if (address(debtContract) != address(0)) {
            debtContract.settleRevenue(collected);
        }
        // [/STEP CIR-3]
    }

    /// @notice Split a cash interest payment on `p`: how much of it is the
    ///         fixed-over-floating excess owed to the fixed-rate module.
    /// @dev    Q85, decisions D3 (pool first) and D5 (cumulative netting) in
    ///         docs/Q85-FLOATING-DEBT-DESIGN.md §5.3.
    ///           entitled = max(fixedAccrued − floatingAccrued, 0)
    ///           owed     = max(entitled − excessPaid, 0)
    ///         The excess is the LAST `owed` wei of the position's pending
    ///         interest: a payment reaches it only after every other wei of
    ///         pending interest (the pool's) is paid. Fixed under floating
    ///         ⇒ `entitled == 0` ⇒ everything goes to the revenue
    ///         distributor. Nothing is ever clawed back: if floating later
    ///         overtakes fixed, `owed` is simply zero.
    ///         The caller has ALREADY taken `interestPaid` off
    ///         `p.pending_interest`.
    ///         Bounded transfer: `excess ≤ interestPaid` and
    ///         `excess ≤ owed`.
    function _takeFixedRateExcess(StoredPosition storage p, uint256 interestPaid) internal returns (uint256 excess) {
        FixedRateGap storage g = _fixedRateGap[p.position_id];
        uint256 fixedAccrued = g.fixedAccrued;
        if (fixedAccrued == 0) return 0;
        uint256 owed = CdpInternal.satSub(CdpInternal.satSub(fixedAccrued, g.floatingAccrued), g.excessPaid);
        if (owed == 0) return 0;
        uint256 pendingBefore = p.pending_interest + interestPaid;
        uint256 poolOwed = pendingBefore - (owed < pendingBefore ? owed : pendingBefore);
        if (interestPaid > poolOwed) {
            excess = interestPaid - poolOwed;
            g.excessPaid += uint128(excess);
        }
    }

    /// @notice Send the collected interest to the RevenueDistributor and
    ///         attribute it per collateral denom, atomically.
    /// @dev    EXTERNAL ONLY so `_collectInterestRevenue` can wrap it in
    ///         try/catch and have a partial failure roll back cleanly — it is
    ///         NOT part of the public surface. `onlySelf` is the whole auth
    ///         model: no other caller can reach it, so it needs no further
    ///         gating. Reverting here is caught upstream and the interest is
    ///         burned instead; the repayment itself always succeeds.
    function forwardInterestRevenue(uint256 positionId, uint256 amount) external {
        if (msg.sender != address(this)) revert NotSelf();
        StoredPosition storage p = _positions[positionId];
        IERC20 cdt = IERC20(address(debtContract.cdt()));

        // Affiliate carve (owner ruling 2026-08-20: borrower affiliates are
        // PAID + POINTED; the port had left `_affiliations` as dead
        // bookkeeping while Rust paid on repay out of the revenue slice —
        // `credit_burn_rev_msg` → `split_affiliate_fee`,
        // positions.rs:3694-3849).
        // R77: each row takes its own fee rate of the interest slice FOR THE
        // TIME IT WAS THE NEWEST AFFILIATE in the period since the last
        // payout (Rust `split_affiliate_fee`, positions.rs:3822-3849, and
        // `update_affiliates`, :3646-3676, which wipes the time of every row
        // but the newest after a payment). The port paid every row its full
        // rate on every payment, for ever, clamped in registration order.
        // The period is `[max(first row's time, last payout), now]`. Row i
        // is paid for the part between its own time and the next row's. Rows
        // are in time order (`setAffiliate` appends and never rewrites a
        // time). A period of zero length pays the NEWEST row. The TOTAL stays
        // clamped to `affiliateFeeMax`. Runs inside this self-call's
        // try/catch, so a failure rolls the whole forward back to the burn
        // path — liveness unchanged. Points are best-effort per the house
        // pattern.
        uint256 residual = amount;
        {
            AffiliateData[] storage affs = _affiliations[positionId];
            uint256 n = affs.length;
            if (n > 0) {
                uint256 capLeft =
                    MembraneMath.mulRatio(amount, affiliateFeeMax, MembraneConstants.DECIMAL_FRACTIONAL);
                address ps = pointsSystem;
                uint256 start = affiliatePaidAt[positionId];
                if (affs[0].timeAffiliated > start) start = affs[0].timeAffiliated;
                uint256 span = block.timestamp - start;
                affiliatePaidAt[positionId] = uint64(block.timestamp);
                for (uint256 i = 0; i < n && capLeft > 0; ++i) {
                    uint256 cut = MembraneMath.mulRatio(
                        amount, affs[i].fee, MembraneConstants.DECIMAL_FRACTIONAL
                    );
                    if (span == 0) {
                        if (i + 1 != n) cut = 0;
                    } else {
                        uint256 from = affs[i].timeAffiliated;
                        if (from < start) from = start;
                        uint256 to = block.timestamp;
                        if (i + 1 < n) {
                            to = affs[i + 1].timeAffiliated;
                            if (to < start) to = start;
                        }
                        cut = to > from ? MembraneMath.mulRatio(cut, to - from, span) : 0;
                    }
                    if (cut > capLeft) cut = capLeft;
                    if (cut == 0) continue;
                    capLeft -= cut;
                    address aff = affs[i].affiliate;
                    // Fee-sacrifice (owner design 2026-08-20): pay (1 - r)
                    // of the cut; the sacrificed share is simply NOT carved
                    // and rides the residual to the RevenueDistributor —
                    // protocol revenue is the "boost others' yield" leg
                    // here. Points award stays on the FULL cut; the
                    // multiplier is applied inside the PointsSystem.
                    uint256 payout = cut;
                    if (ps != address(0)) {
                        if (ps.code.length == 0) revert MissingContractCode(ps);
                        uint256 r = IPointsAwardable(ps).sacrificeRatioWad(
                            aff, PointsSystem.Class.Borrower
                        );
                        if (r > 0) {
                            payout = cut
                                - MembraneMath.mulRatio(
                                    cut, r, MembraneConstants.DECIMAL_FRACTIONAL
                                );
                        }
                    }
                    if (payout > 0) {
                        residual -= payout;
                        Tokenfactory.send(cdt, aff, payout);
                    }
                    emit AffiliateFeePaid(positionId, aff, payout);
                    if (ps != address(0)) {
                        try IPointsAwardable(ps).awardAffiliateFee(
                            aff, cut, PointsSystem.Class.Borrower
                        ) {} catch {}
                    }
                }
            }
        }

        Tokenfactory.send(cdt, address(revenueDistributor), residual);
        _attributeRevenueByCollateral(p, residual);
    }

    /// @notice Split `amount` of collected interest revenue across the
    ///         position's collateral assets by COLLATERAL VALUE WEIGHT and
    ///         record each slice at the RevenueDistributor.
    /// @dev    `weight_i = assetValue_i * 1e18 / collateralValue` — which is
    ///         how Rust attributes accrued interest per collateral
    ///         (membrane-core contracts/cdp/src/rates.rs:1249-1280). The CDT
    ///         MUST already have been transferred to the distributor.
    ///         The LAST asset takes the remainder so the slices sum EXACTLY
    ///         to `amount` (same dust idiom as Transmuter.sol:2184-2187).
    function _attributeRevenueByCollateral(StoredPosition storage p, uint256 amount) internal {
        uint256 n = p.collateral_assets.length;
        IRevDistRecordRevenue sink = IRevDistRecordRevenue(address(revenueDistributor));

        // A position can hold ZERO collateral yet still owe debt+interest.
        // CORRECTION on how: NOT via `liquidate` — that asserts solvency on any
        // non-frozen position it leaves open (Cdp.sol:2206), and zero collateral
        // with residual debt is insolvent by definition, so the whole cascade
        // would revert. The reachable path is `extractFrozenUsdc` (the USDC
        // blacklist-auction settlement), which removes 100% of the frozen
        // collateral and deliberately leaves the position insolvent — its own
        // docstring says "that is intentional ... No solvency assertion here."
        //
        // The interest such a position owes is REAL earned revenue and must
        // reach stakers when the owner repays; dropping it would silently
        // destroy it. Fall back to `borrowAsset` — a registered collateral
        // denom (gated by `Collateral.requireBorrowAllowed`) and the asset the
        // debt was underwritten against, so it is the correct tranche.
        //
        // `p.borrowAsset` is never cleared (written only at Cdp.sol:1418 and
        // :1595), so the `NoAttributionKey` revert below is unreachable in
        // production today. Keep it: it is the backstop that lets
        // `_collectInterestRevenue`'s try/catch guarantee a repayment can never
        // be blocked by the revenue path.
        if (n == 0) {
            if (p.borrowAsset == bytes32(0)) revert NoAttributionKey();
            sink.recordRevenue(p.borrowAsset, amount);
            return;
        }

        uint256[] memory prices = _resolvePricesView(p);
        uint256 cv = CdpInternal.collateralValue(_loadMemPosition(p), prices);
        if (cv == 0) {
            // No priced collateral to weight against — attribute the whole
            // slice to the first asset rather than dropping it on the floor.
            sink.recordRevenue(p.collateral_assets[0].asset_denom, amount);
            return;
        }

        uint256 distributed = 0;
        for (uint256 i = 0; i < n; ++i) {
            CdpInternal.CAsset storage entry = p.collateral_assets[i];
            uint256 portion;
            if (i == n - 1) {
                // Last receives the remainder to absorb rounding loss.
                portion = CdpInternal.satSub(amount, distributed);
            } else {
                uint256 px = i < prices.length ? prices[i] : 0;
                uint256 assetV =
                    MembraneMath.mulRatio(px, entry.asset_amount, MembraneConstants.DECIMAL_FRACTIONAL);
                uint256 weight = MembraneMath.mulRatio(assetV, MembraneConstants.DECIMAL_FRACTIONAL, cv);
                portion = MembraneMath.mulRatio(amount, weight, MembraneConstants.DECIMAL_FRACTIONAL);
                distributed += portion;
            }
            // `recordRevenue` reverts on a zero amount — skip empty slices.
            if (portion == 0) continue;
            sink.recordRevenue(entry.asset_denom, portion);
        }
    }

    /// @notice Decrement the system debt ledgers (aggregate via `_retireDebt`,
    ///         per-asset borrow total, supply-cap debt) by `amount` for
    ///         `borrowAsset`.
    function _reduceDebtLedgers(bytes32 borrowAsset, uint256 amount) internal {
        if (amount == 0) return;
        _retireDebt(amount);
        if (borrowAsset != bytes32(0)) {
            totalBorrowedAgainstAsset[borrowAsset] = CdpInternal.satSub(totalBorrowedAgainstAsset[borrowAsset], amount);
            if (supplyCapIndex[borrowAsset] != 0) {
                SupplyCap storage sc = supplyCaps[supplyCapIndex[borrowAsset] - 1];
                sc.debt_total = CdpInternal.satSub(sc.debt_total, amount);
            }
        }
    }

    /// @notice Settle a SOLD blacklist auction: the Auction forwards `proceeds`
    ///         CDT, which repays the position's debt (excess → `sendExcessTo`);
    ///         the FROZEN custodied entries are removed from the position and
    ///         the clone is detached to `winner`, who claims directly from the
    ///         clone once the issuer un-freezes it. LEGACY `extractFrozenUsdc`
    ///         generalized to any custodied denom.
    /// @dev    `onlyAuction`. The position may be left insolvent (residual debt
    ///         after collateral removal) — that is intentional; a subsequent
    ///         conclude/route path handles it. No solvency assertion here.
    ///
    ///         FROZEN-ONLY LOT (owner ruling 2026-09-19; closes SCA-L6). The
    ///         clone is a CONTAINER, and under default-on custody it holds the
    ///         position's whole custodied basket. Handing the container over
    ///         intact therefore sold healthy collateral alongside the frozen
    ///         denom — one Circle blacklisting would have put an entire
    ///         position on a 99%-off block. So settlement now runs in three
    ///         steps, in this order:
    ///           1. EVACUATE every NON-frozen custodied balance out of the
    ///              clone into this contract's shared pool, so it does not
    ///              travel with the container.
    ///           2. Remove only the FROZEN entries from the position's
    ///              accounting ({_removeFrozenCustodiedCollateral}). The
    ///              healthy entries stay on the position, still collateral,
    ///              still backing its debt.
    ///           3. `detach(winner)` + clear `custodyOf`. The clone now holds
    ///              only what was sold.
    ///
    ///         THE FROZEN ENTRIES ARE NOT EVACUATED, and cannot be: every
    ///         `safeTransfer` of a frozen balance reverts. That immovability is
    ///         the entire reason the CONTAINER changes hands instead of the
    ///         tokens. Step 1 touches only balances that are, by predicate,
    ///         movable.
    ///
    ///         WHY `custodyOf` IS CLEARED RATHER THAN RE-MINTED HERE: the
    ///         evacuated funds land in the pool and the pointer goes to zero,
    ///         which is exactly the sub-floor POOLED state — already specified,
    ///         already tested, and safe (the position's remaining entries read
    ///         `custodyOf == 0`, so {_isFrozenFor} probes `address(0)` and
    ///         correctly reports them healthy). The position's NEXT
    ///         deposit/withdraw/close runs {_reconcileCustody}, which mints or
    ///         recycles a fresh clone and migrates the healthy balances back.
    ///         Re-promoting inline was rejected on purpose: this is an
    ///         `onlyAuction` settlement tail. Nothing here can strand a
    ///         winner's funds — `Auction` pulls their CDT inside this same
    ///         transaction, so a revert simply means the buy did not happen —
    ///         but it CAN make the sale impossible, wedging a position whose
    ///         lot nobody can then take. Do not add an unbounded external call
    ///         to this tail.
    ///
    ///         START-VS-SETTLE DRIFT — WAS INTRODUCED HERE, NOW CLOSED IN
    ///         `Auction` (owner-approved 2026-09-19). An earlier draft of this
    ///         note claimed "the whole-clone lot had the same start-vs-settle
    ///         drift — this change narrows the set, it does not introduce the
    ///         timing gap." THAT IS FALSE ON THE FREEZE AXIS, and the freeze
    ///         axis is the whole of it. Pre-change, `quoteFrozenAuction` priced
    ///         EVERY custodied entry and the delivery was the WHOLE CLONE, so
    ///         a denom's freeze state entered neither side: an entry that
    ///         unfroze mid-auction was still priced and still delivered. The
    ///         frozen-only lot puts `_isFrozenFor` on BOTH sides, which is what
    ///         makes them divergeable in the first place — and divergeable by
    ///         a permissionless caller, because `probeFrozen` CLEARS a stale
    ///         `observedFrozen` on a healthy live probe. The most motivated
    ///         caller is the BORROWER, who keeps the entry and still has the
    ///         proceeds applied to their own debt.
    ///
    ///         (The whole-clone lot did carry a different, VALUE-axis drift —
    ///         a balance the issuer destroyed after the quote. That one is
    ///         unchanged and is closed by the same settlement-time re-valuation
    ///         below: a destroyed balance caps that entry's deliverable amount
    ///         at the clone's live balance, i.e. at 0, so it leaves the live
    ///         face and therefore leaves the charge.)
    ///
    ///         THE CLOSURE IS ON THE PRICING SIDE, NOT HERE:
    ///         `Auction._effectiveFrozenFace` re-reads {quoteFrozenAuction} at
    ///         settlement and charges off THAT number outright — no cap against
    ///         the start snapshot (owner ruling 2026-09-19, "charge for what's
    ///         delivered"). So:
    ///
    ///           **WHENEVER THE DELIVERED LOT CAN BE VALUED AT SETTLEMENT, THE
    ///           WINNER PAYS THE DISCOUNTED ORACLE FACE OF THE LOT ACTUALLY
    ///           DELIVERED — EXACTLY, NOT MERELY AT MOST.**
    ///
    ///         True of the pair of functions because the face `Auction` charges
    ///         off and the set THIS function delivers are produced by the same
    ///         {quoteFrozenAuction}, over the same `_isFrozenFor` predicate and
    ///         the same live clone balances, inside the same transaction. A lot
    ///         that SHRANK is charged at its smaller live face; a lot that GREW
    ///         is charged at its larger one instead of riding along free.
    ///         Exact to `mulRatio`'s floor (at most 1 wei of CDT, never in the
    ///         buyer's favour).
    ///
    ///         TWO FORMER STATEMENTS OF THIS ARE RETIRED. "Can never pay for an
    ///         entry they do not receive" was false under the old `min` cap by
    ///         SUBSTITUTION — a priced entry unfreezes, an equal-or-more-
    ///         valuable one freezes in its place, the live face does not fall,
    ///         and the winner pays the full start price for a basket containing
    ///         none of the original entry. "Never pays MORE than the discounted
    ///         oracle face of the lot delivered" was true but one-sided: it
    ///         permitted paying arbitrarily LESS, which is exactly what the cap
    ///         did when the lot grew. The equality above subsumes both; under
    ///         it, per-entry payment holds as a corollary, because the charge is
    ///         derived from nothing but the delivered set.
    ///
    ///         THE ONE BRANCH THAT QUALIFIES IT is a lot the oracle cannot value
    ///         at settlement: `Auction` then falls back to the start snapshot
    ///         if THAT was a valuation, bounded only by the buyer's `maxPrice`,
    ///         and reverts `BlacklistLotUnpriceable` if it was not. A lot valued
    ///         at ZERO is a different state entirely — it IS priceable, and it
    ///         is refused with `NothingToAuction` so the auction can expire into
    ///         the bad-debt cascade.
    ///
    ///         The pricing has to live there rather than in this function
    ///         because this function's only refund channel is `sendExcessTo` —
    ///         the position owner, i.e. the party with the incentive to shrink
    ///         the lot — so refunding an over-charge here would pay the
    ///         griefer. No snapshot of the denom set was needed and no new
    ///         storage was added on either side.
    function extractFrozenCollateral(uint256 positionId, address winner, uint256 proceeds, address sendExcessTo)
        external
        nonReentrant
        onlyAuction
    {
        StoredPosition storage p = _positions[positionId];
        if (!p.exists) revert PositionNotFound(positionId);
        address clone = custodyOf[positionId];
        if (clone == address(0)) revert NoUsdcCustody(positionId);
        if (!isPositionCollateralFrozen(positionId)) revert PositionNotFrozen(positionId);

        _accruePosition(p);
        uint256 debt = CdpInternal.totalPositionDebt(_loadMemPosition(p));
        uint256 repaid = proceeds > debt ? debt : proceeds;
        uint256 excess = proceeds - repaid;

        // Pull proceeds from the Auction, burn the repaid portion, refund excess.
        IERC20 cdt = address(debtContract) != address(0) ? IERC20(address(debtContract.cdt())) : IERC20(address(0));
        if (address(cdt) != address(0) && proceeds > 0) {
            Tokenfactory.pull(cdt, msg.sender, address(this), proceeds);
            if (repaid > 0) Tokenfactory.burn(cdt, address(this), repaid);
            if (excess > 0 && sendExcessTo != address(0)) Tokenfactory.send(cdt, sendExcessTo, excess);
        }

        // Reduce position debt + system ledgers. H1: the ledgers track principal
        // only, so decrement by the principal portion the drain actually removed
        // (not the interest-inclusive `repaid`).
        if (repaid > 0) {
            uint256 principalRepaid = _drainPositionDebt(p, repaid);
            _reduceDebtLedgers(p.borrowAsset, principalRepaid);
        }

        // STEP 1 — EVACUATE the healthy custodied balances out of the clone
        // BEFORE the container changes hands. `pushOut` is the exact reverse of
        // the PROMOTE pattern in {_reconcileCustody}: the clone transfers the
        // tokens to this contract's shared pool and decrements its own ledger,
        // so no allowance is involved and the clone's books stay honest.
        // Balance-sourced, not amount-sourced: push what the clone actually
        // holds, so a fee-on-transfer shortfall or a partial seizure cannot
        // make this revert on a balance that is not there.
        //
        // `pushOut` (LOUD) RATHER THAN `seize` (CLASSIFY-AND-CONTINUE), on
        // purpose. A denom whose issuer publishes no freeze-list ABI and that
        // carries no `observedFrozen` flag reads as healthy here, so if it is
        // in fact frozen this `safeTransfer` reverts and the whole settlement
        // reverts with it. That is the behaviour we want:
        //   - The alternative — `seize`, mark `observedFrozen`, leave the
        //     balance in the clone — would hand the winner an entry the quote
        //     never priced, at the borrower's expense, silently.
        //   - A revert strands nobody. `Auction.settleBlacklistAuction` pulls
        //     the bidder's CDT inside the same transaction, so a revert simply
        //     means the buy did not happen; no one has paid.
        //   - The cure is permissionless and already built for this exact
        //     case: {probeFrozen} detects an unknown-ABI freeze via the clone's
        //     own 1-wei self-transfer, records `observedFrozen`, and the next
        //     auction then classifies the entry correctly and sells it.
        // The cost is that such a position cannot settle a sale until someone
        // probes it. Loud and recoverable beats silent and irreversible.
        //
        // AND THE RECORD IS RECONCILED TO WHAT ACTUALLY LANDED (2026-09-19).
        // The evacuation is balance-sourced but the position's `asset_amount`
        // is not, so a healthy entry could survive the sale still recording
        // more than the pool now holds for it — the pre-existing
        // FEE-ON-TRANSFER CAVEAT on {_reconcileCustody}, which the deposit
        // path's own note says "this change inherits". THAT CLAIM WAS WRONG
        // ABOUT THIS PATH: pre-change every custodied entry was stripped at
        // settlement, so an over-recorded healthy entry could not survive to be
        // paid out; the frozen-only lot is exactly what makes "the entry
        // survives the sale" the normal case, and with it the recorded amount
        // becomes a live claim on the SHARED POOL. The next {_reconcileCustody}
        // promote sends the RECORDED amount from the pool into a fresh clone,
        // so the difference would be covered with other positions' funds.
        //
        // So: measure the delta THIS CONTRACT received (not `pushOut`'s return,
        // which is the CLONE's outbound delta and misses a skim on the hop, and
        // not the clone's pre-transfer balance), and write the position's
        // record down to it. The paired ledger decrements are the SAME two
        // `closePosition` STEP 6 makes on a partial payout —
        // `collateralRateAssurance` and the supply cap — because this is the
        // same operation: collateral leaving the position's books.
        // DELIBERATELY NO `_enforceSupplyCap` RE-CHECK (which `withdraw` does
        // make): the decrement can only move `sc.current` toward the cap, and
        // this is the settlement tail, where a revert cannot strand a winner
        // but CAN wedge a position whose lot nobody can then take.
        //
        // BACK-TO-FRONT, because an entry the shortfall zeroes is spliced out
        // via swap-with-last. Walking downward means the entry swapped into the
        // hole has already been visited. Only entries THIS loop zeroed are
        // spliced; a pre-existing zero-amount entry is left exactly as found.
        {
            for (uint256 i = p.collateral_assets.length; i > 0; --i) {
                uint256 idx = i - 1;
                bytes32 d = p.collateral_assets[idx].asset_denom;
                if (!isCustodiedDenom(d)) continue;
                if (_isFrozenFor(positionId, d)) continue; // sold — must stay
                IERC20 tok = assetToken[d];
                if (address(tok) == address(0)) continue;
                uint256 landed;
                uint256 bal = IPositionCustody(clone).balance(address(tok));
                // CAP AT THIS ENTRY'S RECORDED AMOUNT. `balance()` is the
                // clone's live balance of the ERC20, and `assetToken` is NOT
                // injective — `setAssetToken` is create-once per DENOM, never
                // per TOKEN, so an autonomously-onboarded address-cast denom
                // and a launch-wired label denom can share one ERC20 (the fix
                // for that lives unmerged on `fix/asset-token-denom-injectivity`).
                // Uncapped, evacuating the HEALTHY denom would drain the FROZEN
                // aliased denom's tokens out of the container too, and the
                // winner would pay the face for an empty clone. Only ever
                // shrinks, so it stays inside "push what the clone holds".
                uint256 recordedBefore = p.collateral_assets[idx].asset_amount;
                if (bal > recordedBefore) bal = recordedBefore;
                if (bal > 0) {
                    uint256 poolBefore = tok.balanceOf(address(this));
                    IPositionCustody(clone).pushOut(address(tok), address(this), bal);
                    landed = tok.balanceOf(address(this)) - poolBefore;
                }
                uint256 recorded = recordedBefore;
                // Only ever DOWN. A donation into the clone is not this
                // position's collateral, and crediting it here would inflate
                // the supply cap and the rate-assurance ledger off a transfer
                // nobody accounted for.
                if (landed >= recorded) continue;
                uint256 shortfall = recorded - landed;
                p.collateral_assets[idx].asset_amount = landed;
                collateralRateAssurance[d] = CdpInternal.satSub(collateralRateAssurance[d], shortfall);
                if (supplyCapIndex[d] != 0) {
                    SupplyCap storage sc = supplyCaps[supplyCapIndex[d] - 1];
                    sc.current = CdpInternal.satSub(sc.current, shortfall);
                }
                if (landed == 0) _spliceCollateralEntry(p, idx);
            }
        }

        // STEP 2 — remove ONLY the frozen entries from the position so they are
        // never double-counted. The healthy entries evacuated above STAY on the
        // position and keep backing its debt.
        uint256 faceAmount = _removeFrozenCustodiedCollateral(p, positionId);

        // STEP 3 — hand the (now frozen-only) clone to the auction winner. The
        // position is left POOLED; its next action re-promotes it.
        IPositionCustody(clone).detach(winner);
        delete custodyOf[positionId];

        emit FrozenCollateralExtracted(positionId, winner, clone, faceAmount, repaid);
    }

    /// @notice Route a position whose frozen collateral could NOT be sold into
    ///         the existing bad-debt cascade, and hand the unsold clone to the
    ///         protocol treasury (recovered later if the issuer un-freezes).
    /// @dev    `onlyAuction` — the Auction calls this after a blacklist auction
    ///         expires unsold (it owns the expiry check). Requires EVERY
    ///         remaining collateral entry to be custodied AND frozen for this
    ///         position — i.e. any seizable collateral has already been
    ///         liquidated normally; this is the "residual bad debt backed only
    ///         by frozen collateral" case. (This replaces the former
    ///         single-USDC-entry requirement — the PHASE-C blocker — with the
    ///         predicate that comment prescribed: a position still holding ANY
    ///         un-frozen or pooled entry is healthy on it, and wiping that
    ///         here would hand the owner's good collateral away.)
    ///
    ///         DOES THE FROZEN-ONLY LOT (2026-09-19) CHANGE WHEN THIS GUARD'S
    ///         STATE IS REACHABLE? NO — and the reason is that this function is
    ///         only ever reached on the UNSOLD branch. `Auction`'s
    ///         `concludeUnsoldBlacklistAuction` is the sole caller
    ///         (`onlyAuction`, `Auction.sol:1208`), and it runs INSTEAD OF
    ///         {extractFrozenCollateral}, never after it. So when this guard
    ///         evaluates, no extraction has happened, no entry has been
    ///         evacuated and the position's basket is exactly what it was when
    ///         the auction opened — bit-identical to the pre-change reading.
    ///         The guard is reachable, as before, precisely when every
    ///         remaining entry is frozen.
    ///
    ///         WHAT DOES CHANGE is the state a SOLD auction leaves behind, and
    ///         it is a RESIDUAL, not a clean result. Settlement used to strip
    ///         every custodied entry, so the position emerged holding only
    ///         pooled collateral (often none). Now it emerges still holding its
    ///         healthy custodied entries — which is the point — and those
    ///         entries make this guard FAIL if the position is later auctioned
    ///         again and that second auction goes unsold.
    ///
    ///         The REFUSAL itself is right: a position with live, seizable
    ///         collateral belongs in ordinary liquidation, and
    ///         {_routeFrozenToBadDebtInternal} would otherwise write that
    ///         collateral off into the cascade. What is NOT right, and is
    ///         recorded here as an open residual rather than defended, is the
    ///         STATE THE REFUSAL LEAVES: `concludeUnsoldBlacklistAuction`
    ///         reverts, so the auction record cannot be retired — settle is
    ///         past its window, cancel refuses while the denom is still frozen,
    ///         conclude reverts here — and `startBlacklistAuction` refuses to
    ///         open a new one while the stale record exists. The frozen entry
    ///         is then unsellable until the issuer unfreezes it, even though
    ///         the position is perfectly liquidatable on its healthy entries.
    ///
    ///         THE GUARD PREDATES THIS CHANGE; THE REACHABILITY DOES NOT. It
    ///         needs a position that is BOTH mixed-healthy and carrying a
    ///         previously-sold freeze, and before the frozen-only lot a sale
    ///         left no custodied entry behind, so that combination effectively
    ///         did not arise. It is now the ordinary shape of a position that
    ///         has been through one auction. Recorded as a residual for the
    ///         owner; the plausible cures (let conclude retire the record
    ///         without routing, or let cancel retire an EXPIRED record
    ///         regardless of freeze state) are both behaviour changes and
    ///         neither is ruled.
    function routeFrozenToBadDebt(uint256 positionId) external nonReentrant onlyAuction {
        StoredPosition storage p = _positions[positionId];
        if (!p.exists) revert PositionNotFound(positionId);
        // ZERO-FACE-VALUE ESCAPE (owner ruling 2026-08-27). A clone is NO
        // LONGER required. Two real cases reach here with nothing to detach:
        //   - DESTROYED balance (Tether `destroyBlackFunds`): the clone exists
        //     but holds 0, so the lot quotes 0 and could never be sold.
        //   - POOLED sub-floor position: below CUSTODY_VALUE_FLOOR the
        //     collateral never left the shared pool, so there is no clone at
        //     all and the frozen amount is not individually sellable.
        // Previously both reverted `NoUsdcCustody` here, and because
        // `concludeUnsoldBlacklistAuction` is the ONLY caller (`onlyAuction`)
        // the residual debt had no write-off path whatsoever. The bad-debt
        // cascade is the terminal for both; `_routeFrozenToBadDebtInternal`
        // already no-ops the detach when `clone == address(0)`.
        address clone = custodyOf[positionId];
        if (!isPositionCollateralFrozen(positionId)) revert PositionNotFrozen(positionId);
        uint256 n = p.collateral_assets.length;
        if (n == 0) revert FrozenRoutingRequiresAllFrozen(positionId);
        for (uint256 i = 0; i < n; ++i) {
            bytes32 d = p.collateral_assets[i].asset_denom;
            // EVERY remaining entry must be frozen — custodied or pooled. The
            // custodied-only predicate was the PHASE-C blocker: it wedged any
            // position whose freeze landed on a pooled denom. The invariant
            // that actually matters is unchanged: a position still holding one
            // SEIZABLE entry is healthy on it, and wiping that here would hand
            // the owner's good collateral to the cascade.
            if (!_isFrozenFor(positionId, d)) {
                revert FrozenRoutingRequiresAllFrozen(positionId);
            }
        }
        _accruePosition(p);
        _routeFrozenToBadDebtInternal(p, positionId, clone);
    }

    /// @notice Shared routing core: feed the position's debt into the existing
    ///         bad-debt cascade, wipe ALL of its collateral accounting, hand the
    ///         frozen USDC clone to the protocol, and close the position. The
    ///         caller MUST have accrued `p` and validated the clone is frozen.
    ///         Used by the USDC-ONLY auction-conclude path, where there is no
    ///         non-frozen collateral to run through normal liquidation.
    /// @dev    STALE SENTENCE DELETED 2026-09-19. This doc used to add:
    ///         "Non-frozen collateral (mixed insolvent case from `liquidate`)
    ///         is written off here; its seizure/sale is the LiquidationEngine's
    ///         (currently unwired) responsibility." There is no mixed insolvent
    ///         case and no `liquidate` caller: the ONLY caller is
    ///         {routeFrozenToBadDebt}, which refuses
    ///         (`FrozenRoutingRequiresAllFrozen`) unless EVERY remaining entry
    ///         is frozen. So this function never sees a non-frozen entry, and
    ///         the sentence described a call graph that does not exist.
    function _routeFrozenToBadDebtInternal(StoredPosition storage p, uint256 positionId, address clone) internal {
        uint256 badDebt = CdpInternal.totalPositionDebt(_loadMemPosition(p));
        bytes32 borrowAssetCached = p.borrowAsset;

        // Route the debt into the existing bad-debt cascade, keyed on the
        // frozen custodied collateral — the position's OWN collateral denoms,
        // never a funds denom (LE-D-16: `queueAuction` keys `assetTotalMbrn` /
        // `assetAuction`, a COLLATERAL key space; a funds denom reads an empty
        // slot and silently absorbs nothing). The sole caller guarantees every
        // remaining entry is custodied+frozen. With several frozen denoms the
        // debt is split EQUALLY (remainder to the first): the split only
        // drives per-denom slash attribution, and an equal split keeps this
        // last-resort path free of any oracle dependence that could revert it.
        // No collateral rows => no asset to key the reservation on, and nothing
        // for the disco auction to sell MBRN against. Skip rather than fall back
        // to a funds denom (which would re-open exactly this defect class).
        //
        // R125: each chunk takes the WHOLE waterfall (`_absorbBadDebt`), the
        // same as a liquidation's bad debt: reserve, Disco revenue, Disco
        // auction, junior, senior. This path used to call
        // `ltvDisco.queueAuction` directly and ignore the answer. The Disco
        // reserves at most the MBRN staked under the asset, so the debt above
        // that left the books with no sink behind it. And with no `try`, an
        // asset with an MBRN sale already open (`AuctionAlreadyActive`)
        // blocked the write-off. In the waterfall every sink sits in a `try`
        // and passes the rest on.
        if (badDebt > 0 && p.collateral_assets.length > 0) {
            uint256 entries = p.collateral_assets.length;
            if (entries == 1) {
                // Read the denom off the position (correct by construction) —
                // `_custodiedDenomIn` would return bytes32(0) if the sole entry
                // ever arrived non-custodied, and a zero key re-opens LE-D-16.
                bytes32 asset = p.collateral_assets[0].asset_denom;
                _recordBadDebtRecoveryDue(positionId, asset, badDebt);
                _absorbBadDebt(asset, badDebt);
            } else {
                uint256 share = badDebt / entries;
                uint256 first = badDebt - share * (entries - 1);
                for (uint256 i = 0; i < entries; ++i) {
                    uint256 amt = i == 0 ? first : share;
                    if (amt == 0) continue;
                    bytes32 asset = p.collateral_assets[i].asset_denom;
                    _recordBadDebtRecoveryDue(positionId, asset, amt);
                    _absorbBadDebt(asset, amt);
                }
            }
        }

        // Clear debt + reverse the system ledgers (now owned by the cascade).
        // H1: the ledgers track principal only — reverse the principal portion
        // of the written-off debt (badDebt minus its accrued-interest part).
        uint256 principalWritten = badDebt > p.pending_interest ? badDebt - p.pending_interest : 0;
        delete p.rate_segments;
        delete p.peg_rate_segments;
        // WRITE-OFF PARITY: cancel the booked-but-now-uncollectable interest
        // off `Debt.basket.pending_revenue` before zeroing it here — the
        // cascade absorbs this debt, nobody will ever repay the interest, and
        // nothing mints revenue any more. Rust cancels pending revenue against
        // bad debt (membrane-core contracts/cdp/src/contract.rs:909-919).
        if (p.pending_interest > 0 && address(debtContract) != address(0)) {
            debtContract.settleRevenue(p.pending_interest);
        }
        p.pending_interest = 0;
        _reduceDebtLedgers(borrowAssetCached, principalWritten);

        // Reverse ALL collateral accounting (frozen + any non-frozen).
        uint256 faceAmount;
        uint256 n = p.collateral_assets.length;
        for (uint256 i = 0; i < n; ++i) {
            CdpInternal.CAsset storage c = p.collateral_assets[i];
            uint256 amt = c.asset_amount;
            if (amt == 0) continue;
            if (isCustodiedDenom(c.asset_denom)) faceAmount += amt;
            collateralRateAssurance[c.asset_denom] = CdpInternal.satSub(collateralRateAssurance[c.asset_denom], amt);
            if (supplyCapIndex[c.asset_denom] != 0) {
                SupplyCap storage sc = supplyCaps[supplyCapIndex[c.asset_denom] - 1];
                sc.current = CdpInternal.satSub(sc.current, amt);
            }
        }
        delete p.collateral_assets;
        delete _affiliations[positionId];
        p.exists = false;

        // Hand the unsold frozen clone to the protocol (it couldn't be sold).
        address treasury = protocolTreasury == address(0) ? owner : protocolTreasury;
        if (clone != address(0)) {
            IPositionCustody(clone).detach(treasury);
            delete custodyOf[positionId];
        }

        emit FrozenRoutedToBadDebt(positionId, clone, treasury, faceAmount, badDebt);
    }

    // -----------------------------------------------------------------
    // Views consumed by other organs / invariants
    // -----------------------------------------------------------------

    function totalBorrowedAgainst(bytes32 asset) external view override returns (uint256) {
        return totalBorrowedAgainstAsset[asset];
    }

    function position(uint256 positionId)
        external
        view
        returns (
            uint256 id,
            address owner_,
            uint256 pendingInterest,
            uint256 totalAccrued,
            uint256 collateralLen,
            uint256 segmentsLen
        )
    {
        StoredPosition storage p = _positions[positionId];
        return (p.position_id, p.owner, p.pending_interest, p.total_interest_accrued, p.collateral_assets.length, p.rate_segments.length);
    }

    function positionDebt(uint256 positionId) external view returns (uint256) {
        return CdpInternal.totalPositionDebt(_loadMemPosition(_positions[positionId]));
    }

    function positionCollateralValue(uint256 positionId) external view returns (uint256) {
        StoredPosition storage p = _positions[positionId];
        uint256[] memory prices = _resolvePrices(p);
        return CdpInternal.collateralValue(_loadMemPosition(p), prices);
    }

    // -----------------------------------------------------------------
    // ILiquidationPositionView — endpoints the LiquidationEngine calls
    // (mirrors Rust Debt::AccrueAndReturnDebt + Collateral::RefreshAndAssess;
    //  the Solidity port merges Debt+Collateral+CDP into this one contract).
    // PORT NOTE: wiring the previously-stubbed engine collateral path.
    // -----------------------------------------------------------------

    /// @notice Non-view: accrue interest then return the position's total debt,
    ///         the credit price, a compatibility-only zero recall estimate, and
    ///         how many deployment venues the position has.
    ///         Engine step 1 (`_step1_debtAccrue`). `onlyEngine`; Step 1.5 owns
    ///         the authoritative gas-bounded venue recall.
    /// @dev    PROPOSAL N4 (gas): `venueCount` is the `deployedTo` length. It
    ///         exists so `LiquidationEngine._step1_5_venueRecall` can skip its
    ///         `getDeployedTo` external call on a position with no venues; see
    ///         the note on {ILiquidationPositionView.accrueAndReadDebt}.
    function accrueAndReadDebt(uint256 positionId, address positionOwner)
        external
        onlyEngine
        returns (uint256 totalDebt, uint256 creditPrice, uint256 venueRecallAmount, uint256 venueCount)
    {
        StoredPosition storage p = _positions[positionId];
        if (!p.exists || p.owner != positionOwner) revert PositionNotFound(positionId);
        _accruePosition(p);
        totalDebt = CdpInternal.totalPositionDebt(_loadMemPosition(p));
        creditPrice = _creditPriceForController();
        // Q89 merge: both gas fixes are kept. Curator line: the engine never
        // consumed the preliminary recall estimate, so the per-venue view
        // sweep is skipped here and the compatibility return is 0; Step 1.5
        // performs the authoritative gas-bounded recall and balance-delta
        // measurement. `master` PROPOSAL N4: `venueCount` is still returned
        // (one storage read) so the engine can skip its `getDeployedTo` call
        // on a position with no venues.
        venueRecallAmount = 0;
        venueCount = p.deployedTo.length;
    }

    /// @notice View variant of {accrueAndReadDebt} (no accrual). Legacy shim for
    ///         callers that only need a stale read.
    function positionDebt(uint256 positionId, address positionOwner)
        external
        view
        returns (uint256 totalDebt, uint256 creditPrice, uint256 venueRecallAmount)
    {
        StoredPosition storage p = _positions[positionId];
        totalDebt = CdpInternal.totalPositionDebt(_loadMemPosition(p));
        creditPrice = _creditPriceForController();
        // Preserve the legacy observer's recallability estimate. The
        // state-changing engine path intentionally skips this preliminary
        // sweep and performs the authoritative measured recall in Step 1.5.
        (venueRecallAmount,) = _retrievableVenueCdt(p, totalDebt);
    }

    /// @notice Engine step 2 (`_step2_collateralAssess`): the position's
    ///         collateral snapshot + LTV scalars. Mirrors Rust
    ///         `Collateral::RefreshAndAssess`.
    /// @dev    A blacklisted USDC custody clone is priced at 0 here so the engine
    ///         leaves it untouched (no seizure/fee/queue/sell role) and reports
    ///         it at full amount in `remainingAmounts` — the frozen USDC is
    ///         resolved by the blacklist auction, not the engine. `anyAssetFrozen`
    ///         flags only oracle circuit-breaker (price-unsafe) assets, which the
    ///         engine treats as a hard stop.
    function positionCollateral(uint256 positionId, address /*positionOwner*/ )
        external
        view
        returns (
            bytes32[] memory assets,
            uint256[] memory amounts,
            uint256[] memory ratios,
            uint256[] memory prices,
            uint256 avgMaxLtv,
            uint256 avgMaxBorrowLtv,
            uint256 avgMaxThresholdToDelay,
            uint256 currentLtv,
            bool anyAssetFrozen
        )
    {
        StoredPosition storage p = _positions[positionId];
        uint256 n = p.collateral_assets.length;
        assets = new bytes32[](n);
        amounts = new uint256[](n);
        ratios = new uint256[](n);
        prices = _liquidationPrices(p, positionId);

        CdpInternal.Position memory mp = _loadMemPosition(p);
        uint256 cv = CdpInternal.collateralValue(mp, prices);
        avgMaxLtv = CdpInternal.avgMaxLTV(mp, prices);

        uint256 frac = MembraneConstants.DECIMAL_FRACTIONAL;
        for (uint256 i = 0; i < n; ++i) {
            CdpInternal.CAsset storage c = p.collateral_assets[i];
            assets[i] = c.asset_denom;
            amounts[i] = c.asset_amount;
            uint256 av = MembraneMath.mulRatio(prices[i], c.asset_amount, frac);
            if (cv != 0) {
                ratios[i] = MembraneMath.mulRatio(av, frac, cv);
                avgMaxBorrowLtv += MembraneMath.mulRatio(c.max_borrow_LTV, av, cv);
                avgMaxThresholdToDelay += MembraneMath.mulRatio(c.max_threshold_to_delay, av, cv);
            }
            if (!_isPriceSafeView(c.asset_denom)) anyAssetFrozen = true;
        }

        uint256 debtValue = MembraneMath.mulRatio(_creditPriceForController(), CdpInternal.totalPositionDebt(mp), frac);
        currentLtv = cv == 0 ? (debtValue > 0 ? type(uint256).max : 0) : MembraneMath.mulRatio(debtValue, frac, cv);
    }

    /// @notice Prices for liquidation: oracle prices with every frozen
    ///         collateral entry (live probe OR engine-observed) forced to 0 so
    ///         the engine leaves it untouched.
    function _liquidationPrices(StoredPosition storage p, uint256 positionId)
        internal
        view
        returns (uint256[] memory prices)
    {
        prices = _resolvePricesView(p);
        uint256 n = p.collateral_assets.length;
        for (uint256 i = 0; i < n; ++i) {
            if (i < prices.length && _isFrozenFor(positionId, p.collateral_assets[i].asset_denom)) {
                prices[i] = 0;
            }
        }
    }

    /// @notice Non-reverting oracle price-safety probe (the `_requirePriceSafe`
    ///         path reverts; the engine needs a boolean).
    function _isPriceSafeView(bytes32 denom) internal view returns (bool) {
        if (address(oracle) == address(0)) return true;
        try oracle.isPriceSafe(denom) returns (bool safe) {
            return safe;
        } catch {
            return false;
        }
    }

    /// @notice Engine steps 9 & 4 (`ICollateralFeeExtractor.pullFee`): physically
    ///         move `amount` of `asset` from the position's lockbox to `recipient`
    ///         (caller/protocol fees, or the LiqQueue). PURE TRANSFER — the
    ///         position's collateral accounting is reconciled afterward by
    ///         `_applyPartialLiquidation`/`_closePositionFully` against the
    ///         engine's reported `remainingAmounts`, so this must NOT touch it.
    /// @dev    A custodied asset is pulled from the position's clone; a pooled
    ///         one from this contract's balance. A KNOWN-frozen asset (probe)
    ///         is priced 0 in `positionCollateral`, so the engine never asks
    ///         for it — but an issuer with an UNKNOWN freeze ABI is only
    ///         discoverable at the transfer itself. That transfer runs behind
    ///         the {SeizureTransfer} guard stack: a genuine freeze returns
    ///         `frozenSkip = true` (the engine skips the asset and continues
    ///         the cascade; this position/denom is marked {observedFrozen} and
    ///         becomes auctionable), while every other failure reverts as
    ///         before. `onlyEngine` — the ONLY write path to {observedFrozen}.
    function pullFee(uint256 positionId, address, /*positionOwner*/ bytes32 asset, uint256 amount, address recipient)
        external
        onlyEngine
        returns (bool frozenSkip)
    {
        if (amount == 0) return false;
        IERC20 token = assetToken[asset];
        if (address(token) == address(0)) return false;
        // A custodied denom below the floor still lives in the CDP pool.
        // REMEDIATION (custody-pooled-extraction): success must move tokens.
        address clone = custodyOf[positionId];
        if (isCustodiedDenom(asset) && clone != address(0)) {
            (, frozenSkip) = IPositionCustody(clone).seize(address(token), recipient, amount);
        } else {
            (, frozenSkip) = SeizureTransfer.attempt(token, recipient, amount);
        }
        if (frozenSkip) _markObservedFrozen(positionId, asset, amount);
    }

    /// @notice Record an engine-observed issuer freeze for (position, denom).
    ///         See the {observedFrozen} security invariant: callers are the
    ///         two `onlyEngine` seizure sites ONLY.
    function _markObservedFrozen(uint256 positionId, bytes32 denom, uint256 amount) internal {
        if (!observedFrozen[positionId][denom]) {
            observedFrozen[positionId][denom] = true;
            emit FrozenCollateralSkipped(positionId, denom, amount);
        }
    }

    /// @notice Engine step 5 view: a conservative upper bound on what the sell
    ///         wall could absorb. Returns 0 when no router is wired (sell wall
    ///         skipped). The actual swap is executed by {sellCollateralViaWall}.
    function sellWallAbsorb(uint256, /*positionId*/ address /*positionOwner*/ ) external view returns (uint256) {
        return sellWallRouter == address(0) ? 0 : type(uint256).max;
    }

    /// @notice Engine step 5 EXECUTION (`_step5_sellWall`): swap the per-asset
    ///         `amounts` of `denoms` to CDT via the pluggable sell-wall router,
    ///         burn the proceeds against the position's debt, and return the CDT
    ///         repaid. Mirrors Rust `Collateral::AuthorizedSellCollateral`.
    /// @dev    `onlyEngine`. Sends collateral to the router (pooled assets from
    ///         the CDP; custodied assets pulled from the position's clone
    ///         first), the router returns CDT, which is burned (matching the
    ///         `debtRepaid` the engine reports for settlement). `minCdtOut`
    ///         bounds aggregate slippage. Returns 0 (no-op) when no router is
    ///         wired — leftover debt then falls to the bad-debt cascade. The
    ///         engine reduces its in-memory `collateralAmounts` by `amounts`
    ///         for every entry NOT flagged in `frozenSkip`, so
    ///         `_applyPartialLiquidation` reconciles the accounting.
    ///
    ///         FREEZE DISCOVERY: the seizure transfer for each denom runs
    ///         behind the {SeizureTransfer} guard stack. A genuine issuer
    ///         freeze flags `frozenSkip[i]` (the denom is skipped, marked
    ///         {observedFrozen}, and the cascade continues on the remaining
    ///         denoms); all other transfer failures revert.
    function sellCollateralViaWall(
        uint256 positionId,
        address, /*positionOwner*/
        bytes32[] calldata denoms,
        uint256[] calldata amounts,
        uint256 minCdtOut
    ) external onlyEngine returns (uint256 cdtRepaid, bool[] memory frozenSkip) {
        frozenSkip = new bool[](denoms.length);
        address router = sellWallRouter;
        if (router == address(0)) return (0, frozenSkip);
        IERC20 cdt = address(debtContract) != address(0) ? IERC20(address(debtContract.cdt())) : IERC20(address(0));
        if (address(cdt) == address(0)) return (0, frozenSkip);

        uint256 balBefore = cdt.balanceOf(address(this));
        for (uint256 i = 0; i < denoms.length; ++i) {
            uint256 amt = amounts[i];
            if (amt == 0) continue;
            IERC20 token = assetToken[denoms[i]];
            if (address(token) == address(0)) continue;
            if (observedFrozen[positionId][denoms[i]]) {
                // Already marked earlier in this cascade (fee leg) or a prior
                // liquidation — never re-attempt the transfer.
                frozenSkip[i] = true;
                continue;
            }
            address clone = custodyOf[positionId];
            if (isCustodiedDenom(denoms[i]) && clone != address(0)) {
                // Pull isolated collateral out of the position's clone first.
                // Sub-floor custody denoms use the pooled seizure branch below.
                (uint256 got, bool fz) = IPositionCustody(clone).seize(address(token), address(this), amt);
                if (fz) {
                    _markObservedFrozen(positionId, denoms[i], amt);
                    frozenSkip[i] = true;
                    continue;
                }
                amt = got;
                if (amt == 0) continue;
                // Forward to the router: a plain send — the tokens just moved
                // OUT of the clone fine, so a failure here is a THIS-contract/
                // router-side problem, not a position freeze.
                Tokenfactory.send(token, router, amt);
            } else {
                (uint256 sent, bool fz) = SeizureTransfer.attempt(token, router, amt);
                if (fz) {
                    _markObservedFrozen(positionId, denoms[i], amt);
                    frozenSkip[i] = true;
                    continue;
                }
                amt = sent;
                if (amt == 0) continue;
            }
            ISellWallRouter(router).sellToCdt(address(token), amt, 0);
        }
        cdtRepaid = cdt.balanceOf(address(this)) - balBefore;
        if (cdtRepaid < minCdtOut) revert SellWallSlippage(cdtRepaid, minCdtOut);
        if (cdtRepaid > 0) Tokenfactory.burn(cdt, address(this), cdtRepaid);
        emit SellWallExecuted(positionId, cdtRepaid);
    }

    /// @notice Total CDT recallable from a position's deployment venues, capped
    ///         at `cap`. Gas-metered, revert-safe per venue. Observer estimate
    ///         only (curator line): the liquidation path does not consume the
    ///         total; Step 1.5 re-queries and balance-deltas.
    /// @dev    PROPOSAL N4 (gas): also returns `venueCount` — the length of the
    ///         `deployedTo` array this walk already loads. It must stay
    ///         EXACTLY `getDeployedTo(positionId).length` — never a count of
    ///         non-zero-address, non-banned or non-reverting venues — because
    ///         the engine still has observable work (venue bans, skip events)
    ///         to do for venues that report nothing.
    function _retrievableVenueCdt(StoredPosition storage p, uint256 cap)
        internal
        view
        returns (uint256 total, uint256 venueCount)
    {
        uint256 vn = p.deployedTo.length;
        venueCount = vn;
        for (uint256 i = 0; i < vn; ++i) {
            address venue = p.deployedTo[i].venue;
            if (venue == address(0) || globalVenueBannedUntil[venue] > block.timestamp) continue;
            try IDeployableVenue(venue).retrievableCdt{gas: VENUE_VIEW_GAS_LIMIT}(p.owner) returns (uint256 r) {
                total += r;
            } catch {}
            if (total >= cap) {
                total = cap;
                return (total, venueCount);
            }
        }
        if (total > cap) total = cap;
    }

    function borrowRateDiscount(address user) external view returns (uint256) {
        if (address(systemDiscounts) == address(0)) return 0;
        return systemDiscounts.getDiscountFor(user);
    }

    function supplyCapsLength() external view returns (uint256) {
        return supplyCaps.length;
    }

    /// @notice Number of peg-pool segments on a position. Useful for tests
    ///         that want to verify the peg path populated `peg_rate_segments`.
    function pegRateSegmentsLength(uint256 positionId) external view returns (uint256) {
        return _positions[positionId].peg_rate_segments.length;
    }

    /// @notice Per-position peg segment view. Returns `(amount, rate)` for the
    ///         segment at `idx`.
    function pegRateSegmentAt(uint256 positionId, uint256 idx)
        external
        view
        returns (uint256 amount, uint256 rate)
    {
        CdpInternal.RateSegment storage seg = _positions[positionId].peg_rate_segments[idx];
        return (seg.amount, seg.fixedRate);
    }

    /// @notice Regular segment view. Same shape as `pegRateSegmentAt`.
    function rateSegmentAt(uint256 positionId, uint256 idx)
        external
        view
        returns (uint256 amount, uint256 rate)
    {
        CdpInternal.RateSegment storage seg = _positions[positionId].rate_segments[idx];
        return (seg.amount, seg.fixedRate);
    }

    // -----------------------------------------------------------------
    // Rate-assurance — `_assertCollateralRateAlignment`
    // -----------------------------------------------------------------

    /// @notice CDP's always-on rate-assurance check.
    /// @dev    Audit M-1 fix — read `pending_revenue` from the live
    ///         `Debt.basket`, not from the now-dead `Cdp.pendingRevenue`
    ///         storage. Also populates `max_LTV` per asset from
    ///         `Collateral.currentMaxLTV` so the `inv_max_ltv_capped`
    ///         check is meaningful.
    ///
    ///         REMEDIATION (Stream 3.D revert): the persistent
    ///         autonomous-freeze flag is gone. Breaches now revert the
    ///         current transaction directly; state never persists.
    function _assertCollateralRateAlignment() internal {
        if (!_checkCollateralRateAlignment()) {
            revert CollateralRateAssuranceFailed(bytes32(0), 0, 0);
        }
        emit CollateralRateAlignmentChecked(bytes32(0));
    }

    /// @notice Non-reverting variant of `_assertCollateralRateAlignment`.
    /// @dev    Returns `true` iff every predicate currently holds. Kept
    ///         as an internal helper for views / off-chain probes; the
    ///         autonomous-freeze trigger that previously consumed it has
    ///         been deleted alongside the persistent freeze flag.
    function _checkCollateralRateAlignment() internal view returns (bool) {
        // [STEP 1: assemble basket snapshot]
        CdpInvariants.Basket memory b;
        b.credit_minted = int256(creditMinted());

        // Audit M-1: read pending revenue from Debt, not the dead
        // `Cdp.pendingRevenue` storage that no callsite writes.
        if (address(debtContract) != address(0)) {
            Debt.Basket memory db = _readDebtBasket();
            b.pending_revenue = int256(db.pending_revenue);
        }
        b.pending_bad_debt = int256(pendingBadDebt);

        b.collateral_types = new CdpInvariants.CollateralType[](supplyCaps.length);
        b.collateral_supply_caps = new CdpInvariants.SupplyCap[](supplyCaps.length);
        Collateral coll = collateral;
        bool collWired = address(coll) != address(0);
        for (uint256 i = 0; i < supplyCaps.length; ++i) {
            SupplyCap memory sc = supplyCaps[i];
            uint256 ltv = 0;
            uint256 cap = 0;
            if (collWired) {
                try coll.currentMaxLTV(sc.asset_denom) returns (uint256 v) {
                    ltv = v;
                } catch {
                    ltv = 0;
                }
                try coll.ltvCap(sc.asset_denom) returns (uint256 c) {
                    cap = c;
                } catch {
                    cap = 0;
                }
            }
            b.collateral_types[i] =
                CdpInvariants.CollateralType({denom: sc.asset_denom, max_LTV: ltv, max_ltv_cap: cap});
            b.collateral_supply_caps[i] =
                CdpInvariants.SupplyCap({denom: sc.asset_denom, current: sc.current, cap: sc.cap});
        }
        // [/STEP 1]

        // [STEP 2: assemble config snapshot]
        CdpInvariants.Config memory c;
        c.owner = owner;
        c.governance = governance;
        c.liq_fee = 0; // Q58: protocol liquidation fee deleted (structurally zero)
        c.affiliate_fee_max = affiliateFeeMax;
        c.liquidation_stat_limit = liquidationStatLimit;
        // [/STEP 2]

        // [STEP 3: run predicates]
        if (!CdpInvariants.inv_no_unilateral_capital_loss_path_CDP(b, c)) return false;
        if (!CdpInvariants.inv_credit_minted_nonneg(b)) return false;
        if (!CdpInvariants.inv_pending_revenue_nonneg(b)) return false;
        if (!CdpInvariants.inv_pending_bad_debt_nonneg(b)) return false;
        if (!CdpInvariants.inv_liquidation_stats_capped(liquidationStatsLength, c)) return false;
        // [/STEP 3]
        return true;
    }

    // REMEDIATION (Stream 3.D revert): `triggerAutonomousFreeze` and
    // `_tryAutonomousFreezeFromInvariantBreach` are deleted alongside the
    // persistent freeze flag. Invariant breaches now revert the current
    // transaction directly via `_assertCollateralRateAlignment`; the next
    // call is clean.

    /// @notice REMEDIATION (Phase O Stream 4 / Invariant B): structural
    ///         solvency check that runs at the end of every state-changing
    ///         position-touching external. Catches cap-formula bugs in
    ///         `increaseDebt` by re-deriving solvency from scratch via a
    ///         DIFFERENT path: collateral × maxLtv × price >= debt × creditPrice.
    ///         If any state mutation produces an under-collateralized
    ///         position, this assertion reverts the transaction.
    ///
    ///         WHY THIS CATCHES MINT BUGS: the cap check at mint time uses
    ///         the same formula as this assertion, but it's evaluated against
    ///         pre-state. This assertion evaluates against post-state, AND
    ///         it uses live oracle reads + currentMaxLTV reads (which can
    ///         change since the cap was checked). If anything has drifted
    ///         in a way that produces under-collateralization, this catches it.
    ///
    ///         OWNER APPROVAL 2026-09-22 ("yes") — NO-WORSE RULE. This assert
    ///         used to be absolute: any position above the LIVE line reverted,
    ///         whatever the operation did. Combined with master's liquidation
    ///         gate reading the STORED snapshot, that BRICKED a position after
    ///         a live LTV drop (`docs/LTV-CHANGE-PARITY-AUDIT.md` §3 row 5b):
    ///         partial repay reverted here, `accrue` reverted here, and
    ///         `liquidate` still saw the stale snapshot and called it solvent —
    ///         so the borrower could neither cure nor be cured. `withdraw`
    ///         reverted too, removing the last escape.
    ///
    ///         The fix is to gate on the DIRECTION of the change, not on the
    ///         level: revert only when the position is under-collateralized
    ///         AND this operation made the ratio WORSE. An operation that
    ///         improves an already-bad position — a partial repay, a deposit —
    ///         is the cure path and must always be allowed. `increaseDebt` and
    ///         `withdraw` worsen by construction, so their behaviour is
    ///         unchanged; they revert exactly as before.
    ///
    ///         `accrue` drops the assert entirely (see {accrue}): interest on
    ///         an underwater position is the EXPECTED pre-liquidation state,
    ///         not an invariant breach, and liquidation is what enforces
    ///         solvency there.
    ///
    /// @dev    Cost: O(numCollateralAssets) per call, now paid twice (pre and
    ///         post). Positions typically have 1-3 collateral types.
    ///         The caller MUST capture `preDebt`/`preColl` via
    ///         {_solvencyPair} BEFORE mutating, and MUST have called
    ///         {_pokeLtvGlides} first so both readings see the same line.
    function _assertPositionSolventPostOp(StoredPosition storage p, uint256 preDebt, uint256 preColl)
        internal
        view
    {
        (uint256 debtValueUSD, uint256 collateralBackedUSD) = _solvencyPair(p);
        if (debtValueUSD == 0) return; // no debt → trivially solvent
        if (debtValueUSD <= collateralBackedUSD) return; // solvent → nothing to say
        if (!_ratioWorsened(preDebt, preColl, debtValueUSD, collateralBackedUSD)) return;
        revert PositionUnsolventPostOp(p.position_id, debtValueUSD, collateralBackedUSD);
    }

    /// @dev Is `postDebt/postColl > preDebt/preColl`? Compared by
    ///      cross-multiplication so no division rounds the answer.
    ///      Overflow: both operands are USD WAD values bounded by
    ///      (token amount × price), realistically < 2^160 each, so the
    ///      products stay far inside 256 bits.
    ///      Zero-denominator cases are explicit rather than implicit because
    ///      "no collateral" is a real state here (a fully-withdrawn position
    ///      carrying residual debt), and treating it as 0/0 would silently
    ///      let debt grow against nothing.
    ///      `internal` rather than `private` ONLY so a test harness can fuzz
    ///      it directly: the `preColl == 0` / `postColl == 0` branches encode
    ///      real states (a position carrying residual debt with its collateral
    ///      valued at zero) that are awkward to drive end-to-end, and a
    ///      cross-multiplication is exactly the kind of thing that passes
    ///      integration tests with its operands transposed. No production
    ///      caller outside this contract exists, and `pure` costs no bytecode.
    function _ratioWorsened(uint256 preDebt, uint256 preColl, uint256 postDebt, uint256 postColl)
        internal
        pure
        returns (bool)
    {
        if (postColl == 0) {
            // Post ratio is infinite: worse than any finite pre ratio, and
            // worse than an infinite pre ratio only if the debt grew.
            return preColl != 0 || postDebt > preDebt;
        }
        if (preColl == 0) {
            // Pre ratio was infinite (had debt, no backing) ⇒ a finite post
            // ratio is an improvement. Pre had NO debt either ⇒ this op
            // created debt against nothing, which is a worsening.
            return preDebt == 0;
        }
        return postDebt * preColl > preDebt * postColl;
    }

    /// @notice The Invariant-B measurement, split out so a caller can take the
    ///         PRE-op reading with exactly the same arithmetic the post-op
    ///         assert uses. Live oracle + live `currentMaxLTV` reads,
    ///         deliberately independent of any cached `max_borrow_LTV`.
    function _solvencyPair(StoredPosition storage p)
        internal
        view
        returns (uint256 debtValueUSD, uint256 collateralBackedUSD)
    {
        // [STEP 1] Sum the post-state debt from the in-storage segments.
        uint256 debtCdt = p.pending_interest;
        for (uint256 i = 0; i < p.rate_segments.length; ++i) {
            debtCdt += p.rate_segments[i].amount;
        }
        for (uint256 i = 0; i < p.peg_rate_segments.length; ++i) {
            debtCdt += p.peg_rate_segments[i].amount;
        }
        // No debt → both legs stay 0, which `_assertPositionSolventPostOp`
        // reads as "trivially solvent" and `_ratioWorsened` never sees.
        if (debtCdt == 0) return (0, 0);

        // [STEP 2] Convert debt to USD via the live credit-price reader.
        // The reader has a 3-tier fallback (oracle → snapshot → peg) so it
        // cannot DoS; worst case it returns the peg (1e18) and the check
        // proceeds against a 1:1 valuation.
        uint256 creditPrice = _creditPriceForController();
        debtValueUSD = MembraneMath.mulRatio(debtCdt, creditPrice, MembraneConstants.DECIMAL_FRACTIONAL);

        // [STEP 3] Re-derive the collateral-backed USD from scratch using
        // LIVE oracle + LIVE currentMaxLTV reads. Deliberately INDEPENDENT
        // of any cached `max_borrow_LTV` on the position so cap-formula
        // bugs in `increaseDebt` cannot mask under-collateralization.
        for (uint256 i = 0; i < p.collateral_assets.length; ++i) {
            CdpInternal.CAsset memory c = p.collateral_assets[i];
            uint256 price = 0;
            if (address(oracle) != address(0)) {
                try oracle.getPrice(c.asset_denom) returns (uint256 px, uint256) {
                    price = px;
                } catch {}
            }
            uint256 maxLtv = 0;
            if (address(collateral) != address(0)) {
                try collateral.currentMaxLTV(c.asset_denom) returns (uint256 ltv) {
                    maxLtv = ltv;
                } catch {}
            }
            uint256 collateralValueAtMaxLtv = MembraneMath.mulRatio(
                MembraneMath.mulRatio(c.asset_amount, price, MembraneConstants.DECIMAL_FRACTIONAL),
                maxLtv,
                MembraneConstants.DECIMAL_FRACTIONAL
            );
            collateralBackedUSD += collateralValueAtMaxLtv;
        }
    }

    // -----------------------------------------------------------------
    // Internal helpers
    // -----------------------------------------------------------------

    /// @dev Reads the `Debt.basket` Solidity tuple via the public getter.
    ///      The autogen `basket()` returns a 7-tuple (the 7th member is
    ///      `distribute_revenue`, mirroring Rust `Basket.distribute_revenue`);
    ///      we wrap it into the `Debt.Basket` struct used by other helpers in
    ///      this file.
    function _readDebtBasket() internal view returns (Debt.Basket memory db) {
        (
            uint256 minted,
            uint256 pendingRev,
            uint256 debtCap,
            uint256 baseRate,
            uint64 lastAcc,
            bool cb,
            bool distRev
        ) = debtContract.basket();
        db.cdt_minted = minted;
        db.pending_revenue = pendingRev;
        db.debt_cap = debtCap;
        db.base_interest_rate = baseRate;
        db.last_accrued = lastAcc;
        db.circuit_breaker = cb;
        db.distribute_revenue = distRev;
    }

    function _findStoredCassetIdx(StoredPosition storage p, bytes32 denom) internal view returns (uint256) {
        uint256 n = p.collateral_assets.length;
        for (uint256 i = 0; i < n; ++i) {
            if (p.collateral_assets[i].asset_denom == denom) return i;
        }
        return type(uint256).max;
    }

    function _loadMemPosition(StoredPosition storage p) internal view returns (CdpInternal.Position memory mp) {
        mp.position_id = p.position_id;
        mp.collateral_assets = new CdpInternal.CAsset[](p.collateral_assets.length);
        for (uint256 i = 0; i < p.collateral_assets.length; ++i) {
            mp.collateral_assets[i] = p.collateral_assets[i];
        }
        mp.rate_segments = new CdpInternal.RateSegment[](p.rate_segments.length);
        for (uint256 i = 0; i < p.rate_segments.length; ++i) {
            mp.rate_segments[i] = p.rate_segments[i];
        }
        mp.peg_rate_segments = new CdpInternal.RateSegment[](p.peg_rate_segments.length);
        for (uint256 i = 0; i < p.peg_rate_segments.length; ++i) {
            mp.peg_rate_segments[i] = p.peg_rate_segments[i];
        }
        mp.pending_interest = p.pending_interest;
        mp.total_interest_accrued = p.total_interest_accrued;
    }

    /// @notice Advance every one of this position's denoms' LTV glides.
    /// @dev    OWNER RULING 2026-09-22. TWO jobs, both load-bearing:
    ///         (1) `Collateral.currentMaxLTV` is a pure view that never
    ///             advances its own window, so without a poke the line would
    ///             freeze between touches — the stale-snapshot drift again.
    ///         (2) After ONE poke the glide is idempotent for the rest of the
    ///             block, which FIXES the live line for the whole transaction.
    ///             The Invariant-B no-worse rule depends on that: pre- and
    ///             post-op solvency must be measured against the same line, or
    ///             a line that moved mid-tx gets blamed on the operation.
    ///             Callers that capture a pre-op reading MUST call this first.
    ///
    ///         COST, honestly (an earlier version of this comment claimed "a
    ///         call plus two SLOADs per denom" — that was wrong and the
    ///         refuter caught it): `pokeLtv` calls `targetMaxLTV`
    ///         UNCONDITIONALLY before it can decide whether to write, and
    ///         `targetMaxLTV` reads the whole `AssetParams` record and then
    ///         cross-calls `LtvDisco.queryAverageLTV`. So a steady-state,
    ///         write-free poke still costs roughly ELEVEN cold SLOADs and TWO
    ///         external calls per denom. Cheap relative to a liquidation
    ///         cascade, not free, and not two SLOADs.
    ///
    ///         WHY try/catch (refuter M-2): before this, a revert anywhere in
    ///         `targetMaxLTV` — most plausibly inside
    ///         `LtvDisco.queryAverageLTV` — propagated and bricked every
    ///         caller. Master only exposed `deposit`/`withdraw` to that; this
    ///         branch put the poke on `liquidate`, `repay`, `closePosition`
    ///         and `increaseDebt` too, i.e. on the revert-free liquidation
    ///         tail. A FAILED CRANK IS SAFE: the glide simply stays where it
    ///         was, callers read the last good line, and the next poke retries.
    ///         Bricking liquidation to force a line refresh is not a trade
    ///         worth making. The empty catch is deliberate — there is no
    ///         partial state to unwind, because `pokeLtv` either writes its
    ///         whole triple or writes nothing.
    function _pokeLtvGlides(StoredPosition storage p) internal {
        if (address(collateral) == address(0)) return;
        for (uint256 i = 0; i < p.collateral_assets.length; ++i) {
            try collateral.pokeLtv(p.collateral_assets[i].asset_denom) {} catch {}
        }
    }

    /// @dev OWNER RULING 2026-09-22 (LTV change cap): crank the registry's
    ///      glide BEFORE reading it, then write the result onto the position.
    ///      `Collateral.currentMaxLTV` is a pure view that never advances its
    ///      own window, so without the poke a position would settle against a
    ///      line that stopped moving whenever the asset was last touched —
    ///      reintroducing, one window at a time, exactly the stale-snapshot
    ///      drift this refresh exists to remove.
    function _refreshLtvFromCollateral(StoredPosition storage p) internal {
        if (address(collateral) == address(0)) return;
        _pokeLtvGlides(p);
        for (uint256 i = 0; i < p.collateral_assets.length; ++i) {
            uint256 ltv = collateral.currentMaxLTV(p.collateral_assets[i].asset_denom);
            p.collateral_assets[i].max_LTV = ltv;
            // PORT-ONLY: borrow LTV = max LTV - BORROW_LTV_GAP (see deposit path).
            p.collateral_assets[i].max_borrow_LTV = ltv > MembraneConstants.BORROW_LTV_GAP
                ? ltv - MembraneConstants.BORROW_LTV_GAP
                : 0;
            // D1 fix: keep the delay band in sync with the registry too.
            p.collateral_assets[i].max_threshold_to_delay =
                collateral.currentThresholdToDelay(p.collateral_assets[i].asset_denom);
        }
    }

    /// @notice Audit M-6 — swap-and-pop the entry at `idx`. Called when
    ///         a collateral entry's `asset_amount` reaches zero.
    function _spliceCollateralEntry(StoredPosition storage p, uint256 idx) internal {
        uint256 last = p.collateral_assets.length - 1;
        if (idx != last) {
            p.collateral_assets[idx] = p.collateral_assets[last];
        }
        p.collateral_assets.pop();
    }

    /// @notice Resolve oracle prices for every asset in `p.collateral_assets`
    ///         and return them in matching order. Audit C-3 — replaces the
    ///         caller-supplied price arrays.
    /// @dev    Reverts with `OracleNotSet` if `oracle == address(0)`.
    ///         Reverts via the oracle's `whenPriceSafe(asset)` modifier
    ///         on any unsafe price.
    /// @notice Points-hook forwarder — the Rust
    ///         `check_volatile_window_and_update` call sites
    ///         (`positions.rs:701`, `:1483`) map to this. Callers run it
    ///         AFTER `_accruePosition` and BEFORE their own debt mutation,
    ///         passing the pre-action total debt — that ordering is what
    ///         makes borrow-then-repay inside one window net to zero weight.
    /// @dev    Best-effort: a points/tracker failure must never brick a
    ///         repay or a borrow (house pattern: LtvDisco's
    ///         `PointsCreditFailed`). Loop bounded by
    ///         MAX_COLLATERAL_ASSETS = 9.
    function _notifyPoints(StoredPosition storage p, uint256 positionId, uint256 totalDebt)
        private
    {
        address ps = pointsSystem;
        if (ps.code.length == 0) return;
        uint256 n = p.collateral_assets.length;
        bytes32[] memory denoms = new bytes32[](n);
        for (uint256 i = 0; i < n; ++i) {
            denoms[i] = p.collateral_assets[i].asset_denom;
        }
        try IPointsDebtSource(ps).onDebtAction(positionId, p.owner, totalDebt, denoms) {}
        catch {
            emit PointsHookFailed(positionId);
        }
    }

    function _resolvePrices(StoredPosition storage p)
        internal
        view
        returns (uint256[] memory prices)
    {
        uint256 n = p.collateral_assets.length;
        prices = new uint256[](n);
        if (n == 0) return prices;
        if (address(oracle) == address(0)) revert OracleNotSet();
        for (uint256 i = 0; i < n; ++i) {
            (uint256 px, ) = oracle.getPrice(p.collateral_assets[i].asset_denom);
            prices[i] = px;
        }
    }

    /// @notice Parity C-5 — assert the asset's oracle path is currently
    ///         safe (no breaker trip, no stale fallback, no source
    ///         disagreement). Mirrors Rust `check_assets_not_frozen`.
    function _requirePriceSafe(bytes32 denom) internal view {
        if (address(oracle) == address(0)) return; // bootstrap path
        if (!oracle.isPriceSafe(denom)) revert PriceUnsafe(denom);
    }

    /// @notice Parity C-6 — enforce per-asset supply cap.
    /// @dev    Two cap shapes are accepted to avoid breaking the existing
    ///         test surface:
    ///         (a) `cap <= DECIMAL_FRACTIONAL` (ratio): the cap is the
    ///             max share of the basket TOTAL `current` for this asset,
    ///             as a WAD fraction (decimals-independent).
    ///         (b) `cap > DECIMAL_FRACTIONAL` (absolute): the cap is an
    ///             absolute token amount in CANONICAL 18-dec units
    ///             (`DecimalNormalizer.toCanonical` of the native amount).
    ///         Mode (a) mirrors Rust `risk_engine.rs:154-207` exactly;
    ///         mode (b) preserves the registerSupplyCap(1_000_000e18)
    ///         pattern used in the existing test rig.
    ///
    ///         PORT-ONLY decimals normalization (Cosmos denoms are uniform;
    ///         EVM collateral is not): `sc.current` stays RAW at every write
    ///         site — normalization happens only here, at enforcement.
    ///         Rationale: comparing raw units made (b) inexpressible below
    ///         1e18 raw (a 10M cap on a 6-dec token = 1e13 raw would be
    ///         silently reinterpreted as a ratio), and made (a)'s basket
    ///         total meaningless across mixed-decimal assets (1e13 raw
    ///         6-dec + 1e25 raw 18-dec). For 18-dec assets `toCanonical`
    ///         is the identity, so pre-existing behavior is unchanged.
    function _enforceSupplyCap(SupplyCap storage sc) internal view {
        if (sc.cap == 0) return;
        uint256 cur = _canonicalCapUnits(sc.asset_denom, sc.current);
        if (sc.cap > MembraneConstants.DECIMAL_FRACTIONAL) {
            // Absolute cap — canonical 18-dec units on both sides.
            if (cur > sc.cap) revert SupplyCapExceeded(sc.asset_denom, cur, sc.cap);
            return;
        }
        // Ratio cap — current / basketTotal <= sc.cap. We approximate
        // basketTotal as the sum of every supplyCap[].current, each
        // normalized to canonical units so mixed-decimal baskets compare
        // like-for-like. Cheap to iterate because `supplyCaps.length` is
        // governance-bounded.
        uint256 total = 0;
        for (uint256 i = 0; i < supplyCaps.length; ++i) {
            total += _canonicalCapUnits(supplyCaps[i].asset_denom, supplyCaps[i].current);
        }
        if (total == 0) return; // bootstrap
        uint256 ratio = MembraneMath.mulRatio(cur, MembraneConstants.DECIMAL_FRACTIONAL, total);
        if (ratio > sc.cap) revert SupplyCapExceeded(sc.asset_denom, ratio, sc.cap);
    }

    /// @dev Supply-cap unit normalization: raw native amount → canonical
    ///      18-dec. `assetDecimals` 0-sentinel (never captured) ⇒ 18.
    function _canonicalCapUnits(bytes32 denom, uint256 amount) internal view returns (uint256) {
        uint8 dec = assetDecimals[denom];
        return DecimalNormalizer.toCanonical(amount, dec == 0 ? 18 : dec);
    }

    // -----------------------------------------------------------------
    // Rate engine — Class D port of rates.rs
    // -----------------------------------------------------------------

    /// @notice Run the per-position accrual loop, mirroring Rust `accrue`
    ///         (rates.rs:949-1338) at structural fidelity.
    ///
    /// @dev    PORT (REMEDIATION Major-C-1; Q85 / R58 floating index):
    ///         0. Refresh the floating rate and advance `rateIndex`
    ///            (`_refreshAdaptiveRate`).
    ///         1. elapsed = now - p.lastAccrued.
    ///         2. Floating interest = principal * (rateIndex -
    ///            p.rateIndexAtLastAccrual) / 1e18 / SECONDS_PER_YEAR.
    ///         3. Carry coverage, then the R16 stress surcharge.
    ///         4. Apply SystemDiscounts via `applyDiscount`.
    ///         5. Add discounted interest to `pending_interest`,
    ///            `total_interest_accrued` and the Debt revenue ledger.
    ///         6. Update p.lastAccrued and the index snapshot.
    ///
    ///         Per-asset pending_revenue routing is owned by the
    ///         RevenueDistributor (Phase C), not the rate engine.
    /// @notice Carry-spine (CS-1, PORT-ONLY N4): measured deployed principal
    ///         across this position's allocator-bound CuratorVaults.
    /// @dev    A venue counts iff this position owns its per-user stamp. A
    ///         failed-recall ban pauses recall attempts but does not revoke the
    ///         zero-interest treatment of principal that remains deployed. The
    ///         SET-ONCE CuratorAllocator's `principalOf` ledger is the only amount
    ///         authority; vault `coverageOf` marks and factory owner lists are
    ///         not consulted. The read is gas-capped and fail-closed, so an
    ///         unwired/reverting allocator contributes zero coverage. The
    ///         pointer walk remains bounded at three venues.
    /// @notice PORT-ONLY (N4) read view: the coverage `_accruePosition` would
    ///         measure for `positionId` right now, before the
    ///         `min(now, atLastAccrual)` snapshot clamp.
    /// @dev    Exposes the allocator-derived amount for harnesses and
    ///         observers. Returns 0 for an unknown position instead of
    ///         reverting.
    function positionCoverage(uint256 positionId) external view returns (uint256) {
        StoredPosition storage p = _positions[positionId];
        if (!p.exists) return 0;
        return _positionCoverage(p);
    }

    function _positionCoverage(StoredPosition storage p) internal view returns (uint256 cov) {
        if (curatorAllocator.code.length == 0) return 0;
        uint256 n = p.deployedTo.length;
        for (uint256 i = 0; i < n; ++i) {
            address venue = p.deployedTo[i].venue;
            if (venueCoverageClaimedBy[p.owner][venue] != p.position_id) continue;
            cov += _curatorPrincipal(p.owner, venue);
        }
    }

    /// @dev R16: advance the stress index and return (Δcum since the
    ///      position's snapshot, new stored snapshot). A reverting or unwired
    ///      controller charges nothing and KEEPS the old snapshot, so the
    ///      missed window is charged on the next successful read.
    function _stressDelta(StoredPosition storage p) internal returns (uint256 dCum, uint256 snap) {
        snap = p.surchargeCumAtLastAccrual;
        address sc = stressController;
        if (sc == address(0)) return (0, snap);
        try ILiquidityStressIndex(sc).checkpoint() returns (uint256 cum) {
            uint256 next = cum + 1;
            if (snap != 0 && next > snap) dCum = next - snap;
            snap = next;
        } catch {}
    }

    /// @notice Accrue one position after a TOLERANT refresh of the floating
    ///         rate (repay, close, liquidation, settlement, withdraw paths).
    function _accruePosition(StoredPosition storage p) internal {
        _accruePositionAt(p, _refreshAdaptiveRate(false));
    }

    /// @notice Accrue one position against `index`, the value `rateIndex`
    ///         holds after this block's refresh.
    /// @dev    Q85 / R58. Floating principal accrues
    ///         `principal × (index − p.rateIndexAtLastAccrual) / (1e18 × SECONDS_PER_YEAR)`,
    ///         floored once per window. For a window in which the rate did
    ///         not move this is wei-identical to the former
    ///         `principal × rate × elapsed / (1e18 × SECONDS_PER_YEAR)`.
    ///         O(1) in the rate history: no stored rate is read.
    function _accruePositionAt(StoredPosition storage p, uint256 index) internal {
        if (p.rate_segments.length == 0 && p.peg_rate_segments.length == 0) {
            p.lastAccrued = uint64(block.timestamp);
            // No debt: move the index snapshot so new debt is never charged
            // for time before it existed.
            p.rateIndexAtLastAccrual = uint192(index);
            // No debt: move the surcharge snapshot so new debt is never
            // back-charged for stress that predates it.
            (, p.surchargeCumAtLastAccrual) = _stressDelta(p);
            return;
        }
        uint64 prev = p.lastAccrued == 0 ? uint64(block.timestamp) : p.lastAccrued;
        uint256 elapsed = block.timestamp - uint256(prev);
        if (elapsed == 0) return;
        (uint256 dCum, uint256 nextSnap) = _stressDelta(p);
        p.surchargeCumAtLastAccrual = nextSnap;

        // [STEP 1: interest across both pools. Regular pool first, then peg
        //          pool — rates.rs:1186-1224 treats them symmetrically.
        //          FLOATING principal accrues from the index delta; FIXED
        //          principal (Q85 hook, regular pool only) accrues its own
        //          borrower rate. `fixedFloating` is what the fixed principal
        //          accrued against the SAME index — the lender-side reference
        //          of the gap ledger, never charged to the borrower.]
        uint256 gross;
        uint256 principalDebt;
        uint256 fixedPrincipal;
        uint256 fixedGross;
        uint256 fixedFloating;
        {
            (principalDebt, fixedPrincipal, fixedGross) = _sumSegments(p.rate_segments, elapsed);
            (uint256 pegPrincipal,,) = _sumSegments(p.peg_rate_segments, elapsed);
            principalDebt += pegPrincipal;
            uint256 dIndex = index - p.rateIndexAtLastAccrual;
            p.rateIndexAtLastAccrual = uint192(index);
            uint256 denom = 1e18 * MembraneMath.SECONDS_PER_YEAR;
            gross = MembraneMath.mulRatio(principalDebt - fixedPrincipal, dIndex, denom) + fixedGross;
            if (fixedPrincipal > 0) fixedFloating = MembraneMath.mulRatio(fixedPrincipal, dIndex, denom);
        }
        // [/STEP 1]

        // [STEP 1b: carry-spine coverage discount (CS-1/CS-2, PORT-ONLY N4 —
        //          docs/CARRY-SPINE-DESIGN.md §2, HP-A16). Debt covered by the
        //          owner's deployed PRINCIPAL in canonical factory venues
        //          accrues ZERO interest. The window is charged against
        //          min(coverage now, coverage at the last accrual boundary):
        //          every measurement error (mid-window deposit, venue read
        //          failure, unwired factory) lands on the CHARGE side, never
        //          the free side. Applies to BOTH pools' gross interest,
        //          fixed segments included (HP-43(1): a deployed borrower
        //          pays zero regardless of lock structure).]
        uint256 surcharge;
        uint256 uncovered = principalDebt;
        if ((gross > 0 || dCum > 0) && principalDebt > 0) {
            uint256 covNow = _positionCoverage(p);
            uint256 cov = covNow < p.coveredAtLastAccrual ? covNow : p.coveredAtLastAccrual;
            if (cov > 0) {
                uncovered = cov >= principalDebt ? 0 : principalDebt - cov;
                gross = MembraneMath.mulRatio(gross, uncovered, principalDebt);
                emit CoverageApplied(p.position_id, cov, principalDebt);
            }
            p.coveredAtLastAccrual = covNow;
            // R16 stress surcharge on the UNCOVERED principal only, charged
            // from the index integral (annual-rate WAD × seconds), so
            // existing undeployed debt pays from the second stress exists.
            // Q85 (decision D4): the FLOATING share only — a fixed-rate
            // borrower pays one fixed rate (FG-9), so fixed principal is
            // exempt from this floating charge.
            if (dCum > 0 && uncovered > 0) {
                uint256 chargeable = fixedPrincipal == 0
                    ? uncovered
                    : MembraneMath.mulRatio(uncovered, principalDebt - fixedPrincipal, principalDebt);
                surcharge = MembraneMath.mulRatio(chargeable, dCum, 1e18 * MembraneMath.SECONDS_PER_YEAR);
                if (surcharge > 0) emit StressSurchargeAccrued(p.position_id, chargeable, surcharge);
            }
        }
        // (gross == 0 windows skip the coverage read: nothing to discount and
        //  the stale snapshot can only under-count via the min() — charge side.)
        // [/STEP 1b]

        // [STEP 2: apply SystemDiscounts]
        uint256 discount = address(systemDiscounts) != address(0)
            ? systemDiscounts.getDiscountFor(p.owner)
            : 0;
        // The R16 surcharge is added AFTER SystemDiscounts: it is a liquidity
        // penalty on undeployed debt, not interest a discount should shrink.
        uint256 discounted = CdpInternal.applyDiscount(gross, discount) + surcharge;
        // [/STEP 2]

        // [STEP 2b: fixed-versus-floating gap ledger (Q85). Both legs take
        //           the SAME coverage share and the SAME discount as the
        //           interest the borrower was just charged, so the gap is
        //           (fixed − floating) on what was actually billed. Each leg
        //           floors separately: `fixedAccrued` never exceeds the fixed
        //           interest inside `discounted`.]
        if (fixedPrincipal > 0) {
            FixedRateGap storage g = _fixedRateGap[p.position_id];
            g.fixedAccrued += uint128(
                CdpInternal.applyDiscount(MembraneMath.mulRatio(fixedGross, uncovered, principalDebt), discount)
            );
            g.floatingAccrued += uint128(
                CdpInternal.applyDiscount(MembraneMath.mulRatio(fixedFloating, uncovered, principalDebt), discount)
            );
        }
        // [/STEP 2b]

        // [STEP 3: book interest on the position AND on the basket ledger.
        //          Rust books both sides off the SAME figure inside one loop
        //          (rates.rs:1280 `total_pending += new_interest`, :1282
        //          `position.pending_interest += new_interest`). The port
        //          previously only did the position half here and ticked the
        //          basket with an unrelated aggregate formula from `accrue`,
        //          which left two unreconcilable interest ledgers.
        //          `recordAccruedInterest` is a no-op on zero.]
        if (discounted > 0) {
            p.pending_interest += discounted;
            p.total_interest_accrued += discounted;
            if (address(debtContract) != address(0)) {
                debtContract.recordAccruedInterest(discounted);
            }
        }
        // [/STEP 3]

        p.lastAccrued = uint64(block.timestamp);
        emit InterestAccrued(p.position_id, elapsed, gross, discounted);
    }

    /// @notice One pool's principal (the coverage denominator), the part of
    ///         it in fixed-rate segments, and the interest those fixed
    ///         segments accrued over `elapsed` at their own rates
    ///         (Rust `calculate_fixed_rate_accrual`, rates.rs:856-878).
    ///         Floating segments contribute principal only — they accrue from
    ///         the index in `_accruePositionAt`.
    function _sumSegments(CdpInternal.RateSegment[] storage segments, uint256 elapsed)
        internal
        view
        returns (uint256 principalSum, uint256 fixedPrincipal, uint256 fixedGross)
    {
        uint256 n = segments.length;
        for (uint256 i = 0; i < n; ++i) {
            CdpInternal.RateSegment storage seg = segments[i];
            uint256 amount = seg.amount;
            principalSum += amount;
            uint256 fixedRate = seg.fixedRate;
            if (fixedRate != 0 && amount != 0) {
                fixedPrincipal += amount;
                fixedGross += CdpInternal.segmentInterest(amount, fixedRate, elapsed);
            }
        }
    }

    /// @notice Add principal to a pool: to the segment that already carries
    ///         `fixedRate`, else to a new one.
    /// @dev    `fixedRate == 0` is FLOATING debt: ONE segment per pool,
    ///         whatever the rate history. A non-zero `fixedRate` is one
    ///         segment per distinct fixed rate. The list is bounded by
    ///         MAX_RATE_SEGMENTS_PER_POSITION (H2: every debt walk, including
    ///         the permissionless `liquidate()`, is O(segments)); only a
    ///         fixed-rate draw can approach the bound.
    ///         Rust merges variable-rate adds into the existing variable
    ///         segment (the pre-Q85 comment cited `debt_manager.rs:342-350`;
    ///         that file is not in the committed membrane-core tree at
    ///         c87c2ff, so the citation could not be re-read).
    function _addPrincipal(CdpInternal.RateSegment[] storage segments, uint256 amount, uint256 fixedRate) internal {
        uint256 n = segments.length;
        for (uint256 i = 0; i < n; ++i) {
            if (segments[i].fixedRate == fixedRate) {
                segments[i].amount += amount;
                return;
            }
        }
        segments.push(CdpInternal.RateSegment({amount: amount, fixedRate: fixedRate}));
        if (n + 1 > MAX_RATE_SEGMENTS_PER_POSITION) {
            revert TooManyRateSegments(n + 1, MAX_RATE_SEGMENTS_PER_POSITION);
        }
    }

    // REMEDIATION (Q85 / R58): `_accrueSegments` (charged each segment at its
    // stored draw-day `rate`), `_positionEffectiveRate` and
    // `_positionEffectiveRateView` (the collateral-value-weighted mean of the
    // per-asset adaptive rates, stored in the segment at the draw) are
    // DELETED. Every per-asset rate read ONE destination, so the weights
    // averaged numbers that differed only by refresh timing. Floating debt
    // now accrues from the single `rateIndex`.

    // -----------------------------------------------------------------
    // Adaptive-rate destination — avoidance-rate seam (W1 Stage 3)
    // -----------------------------------------------------------------

    /// @notice Advance the floating-rate index to now, then refresh
    ///         `currentAdaptiveRate` toward the avoidance-rate DESTINATION
    ///         with exponential smoothing. Returns the advanced index.
    /// @dev    DESTINATION SWAP (W1 Stage 3, 2026-07-21 — HP-35 / HP-35b):
    ///         the destination is the AVOIDANCE RATE read from the wired
    ///         `IAvoidanceRateSource`, or `ratesConfig.baseInterestRate` when
    ///         no source is wired (the pre-W3 config fallback). It is clamped
    ///         into [minAdaptiveRate, maxAdaptiveRate] and fed to the
    ///         UNCHANGED exponential smoothing
    ///         (`CdpInternal.adaptiveSmoothRate`, Rust `rates.rs:60-109`;
    ///         k = 0 jump and launch anchor per Q58 / PR #35).
    ///
    ///         Q85 / R58 (owner 2026-11-13). ONE rate, ONE clock, ONE index
    ///         (decision D1, docs/Q85-FLOATING-DEBT-DESIGN.md §2):
    ///           STEP 0 integrates the OLD rate over the elapsed window into
    ///           `rateIndex` BEFORE the rate moves, so a refresh can never
    ///           re-price time that already passed (deliberate difference
    ///           from Rust, which applies the new rate to the elapsed window,
    ///           rates.rs:386, :427-430). It runs at the start of EVERY
    ///           accrual, so existing debt follows the smoothed rate.
    ///
    ///         REVERT-VS-HOLD (`strict`). Before Q85 only a draw refreshed,
    ///         so a reverting source could stop a draw and nothing else.
    ///           - `strict` (the draw path): a wired source that cannot be
    ///             read REVERTS `AvoidanceRateSourceUnavailable` — a broken
    ///             source stays visible, no silent fallback.
    ///           - otherwise (repay, close, liquidate, settle, accrue): the
    ///             rate is HELD, the index still advances at the held rate
    ///             and `AdaptiveRateHeld` is emitted. A broken rate source
    ///             must never stall a repayment or a liquidation.
    ///         The unwired path (config fallback) cannot fail.
    function _refreshAdaptiveRate(bool strict) internal returns (uint256 index) {
        uint64 nowTs = uint64(block.timestamp);
        uint256 current = currentAdaptiveRate;

        // [STEP 0: integrate the OLD rate over the elapsed window. Exact —
        //          no division. `lastTs == 0` is the never-refreshed
        //          bootstrap: nothing to integrate.]
        uint64 lastTs = rateLastAccruedAt;
        uint256 elapsed = lastTs == 0 ? 0 : (nowTs > lastTs ? nowTs - lastTs : 0);
        index = uint256(rateIndex) + current * elapsed;
        rateIndex = uint192(index);
        rateLastAccruedAt = nowTs;
        // [/STEP 0]

        // [STEP 1: destination = avoidance rate (wired source) OR the config
        //          fallback `baseInterestRate` (pre-W3 state).]
        address src = avoidanceRateSource;
        uint256 destination;
        bool anchorNow;
        if (src == address(0)) {
            destination = ratesConfig.baseInterestRate;
        } else {
            bool ok;
            // Q58-B launch anchor: the first refresh after discovery jumps
            // to the discovered rate (bootstrap path, STEP 3).
            (ok, destination, anchorNow) = _readAvoidanceSource(src, !adaptiveRateAnchored);
            if (!ok) {
                if (strict) revert AvoidanceRateSourceUnavailable();
                emit AdaptiveRateHeld(current);
                return index;
            }
        }
        // [/STEP 1]

        // [STEP 2: clamp destination into [min, max] before smoothing, as the
        //          prior destination path hard-bounded it.]
        if (destination < ratesConfig.minAdaptiveRate) destination = ratesConfig.minAdaptiveRate;
        if (destination > ratesConfig.maxAdaptiveRate) destination = ratesConfig.maxAdaptiveRate;
        // [/STEP 2]

        // [STEP 3: exponential smoothing toward the destination rate.
        //          REMEDIATION (CDP-rates-smoothing): mirrors Rust
        //          `adaptive_smooth_rate` (rates.rs:60-109). Without
        //          this, a single destination shock would flip the rate
        //          instantaneously — exploitable + bad UX.]
        uint256 smoothed = CdpInternal.adaptiveSmoothRate(
            anchorNow ? 0 : current,
            destination,
            elapsed,
            ratesConfig.minAdaptiveRate,
            ratesConfig.maxAdaptiveRate,
            ratesConfig.adjustmentSpeed
        );
        // [/STEP 3]

        if (smoothed != current) currentAdaptiveRate = smoothed;
        if (anchorNow) {
            adaptiveRateAnchored = true;
            emit AdaptiveRateAnchored(smoothed);
        }
    }

    /// @notice Read the wired avoidance-rate source without letting it revert
    ///         this frame.
    /// @dev    Low-level `staticcall`: a high-level call would run an
    ///         `extcodesize` check in THIS frame, which no `try/catch`
    ///         contains (scripts/check-trycatch-codesize.py). A code-less
    ///         source returns empty data and reads as `ok == false`. The
    ///         calldata is built from the interface, so the selectors are
    ///         type-checked against `IAvoidanceRateSource`
    ///         (implemented by CuratorRegistry — scripts/selector-conformance.json).
    /// @param  wantDiscovered read `avoidanceRateDiscovered()` too (only
    ///         while the launch anchor is still open).
    function _readAvoidanceSource(address src, bool wantDiscovered)
        private
        view
        returns (bool ok, uint256 rate, bool discovered)
    {
        bytes memory ret;
        (ok, ret) = src.staticcall(abi.encodeCall(IAvoidanceRateSource.avoidanceRate, ()));
        if (!ok || ret.length != 32) return (false, 0, false);
        rate = abi.decode(ret, (uint256));
        if (wantDiscovered) {
            (ok, ret) = src.staticcall(abi.encodeCall(IAvoidanceRateSource.avoidanceRateDiscovered, ()));
            if (!ok || ret.length != 32) return (false, 0, false);
            discovered = abi.decode(ret, (uint256)) != 0;
        }
    }

    /// @notice Read the CDT credit price for the CPC controller.
    /// @dev    REMEDIATION (CDP-rates-cpc-oracle). Priority:
    ///         1. `oracle.getPrice(cdtDenom)` when both are wired AND
    ///            `oracle.isPriceSafe(cdtDenom)` returns true.
    ///         2. `creditPriceSnapshot` governance fallback.
    ///         3. `CPC_TARGET_CREDIT_PRICE` (returns the peg ⇒ controller
    ///            silently no-ops).
    ///         Wrapped in try/catch so a broken oracle CANNOT DoS
    ///         borrow-rate refresh (same defense-in-depth posture as the
    ///         Disco-aggregate readers above).
    function _creditPriceForController() internal view returns (uint256 price) {
        (price,) = _creditPriceWithSource();
    }

    /// @notice The credit price AND the tier that produced it.
    /// @dev    REMEDIATION (D7). Same ladder as `_creditPriceForController`
    ///         — identical prices, identical non-reverting posture — but it
    ///         also reports WHY. `Unconfigured` means the CDT feed was never
    ///         wired, so `price` is a default rather than an observation.
    ///         Nothing in the protocol branches on the source; it exists so
    ///         the deploy gate and off-chain probes can tell a real 1.0 from
    ///         a fallback 1.0.
    function _creditPriceWithSource() internal view returns (uint256, CreditPriceSource) {
        bytes32 denom = cdtDenom;
        bool configured = address(oracle) != address(0) && denom != bytes32(0);
        if (configured) {
            try oracle.isPriceSafe(denom) returns (bool safe) {
                if (safe) {
                    try oracle.getPrice(denom) returns (uint256 px, uint256) {
                        if (px > 0) return (px, CreditPriceSource.Oracle);
                    } catch {}
                }
            } catch {}
        }
        uint256 fallbackPrice = creditPriceSnapshot != 0 ? creditPriceSnapshot : CPC_TARGET_CREDIT_PRICE;
        return (fallbackPrice, configured ? CreditPriceSource.OracleDegraded : CreditPriceSource.Unconfigured);
    }

    /// @notice Public view of the credit-price ladder: which tier is live and
    ///         what it returns.
    /// @dev    REMEDIATION (D7). `source == Unconfigured` is the deploy-wiring
    ///         defect this was added to surface: the CPC is running on a
    ///         constant and no error is raised anywhere. Asserted non-
    ///         `Unconfigured` by `DeployFullSystem._assertConformance`.
    /// @return source Tier that produced `price` (see {CreditPriceSource}).
    /// @return price  The credit price the controller would use right now.
    function creditPriceSource() external view returns (CreditPriceSource source, uint256 price) {
        (price, source) = _creditPriceWithSource();
    }

    // REMEDIATION (W1 Stage 3, 2026-07-21): `_discoSupplyAggregates`,
    // `_safeDiscoSupply`, `_safeDiscoLtv` and `_basketTvlAggregates` were
    // DELETED alongside the LtvDisco comparative-rate destination they fed.
    // The destination is now the avoidance-rate seam (see
    // `_refreshAdaptiveRate`). LtvDisco's `comparativeSupply` / `queryAverageLTV`
    // views are now dead on the Cdp side; any cleanup of those views on the
    // LtvDisco contract is deferred (out of scope for Stage 3).

    /// @notice Like `_resolvePrices` but tolerant — returns zeros when
    ///         the oracle is unset (rate-engine bootstrap path).
    function _resolvePricesView(StoredPosition storage p) internal view returns (uint256[] memory prices) {
        uint256 n = p.collateral_assets.length;
        prices = new uint256[](n);
        if (n == 0 || address(oracle) == address(0)) return prices;
        for (uint256 i = 0; i < n; ++i) {
            try oracle.getPrice(p.collateral_assets[i].asset_denom) returns (uint256 px, uint256) {
                prices[i] = px;
            } catch {
                prices[i] = 0;
            }
        }
    }

    // -----------------------------------------------------------------
    // Timelocked config — `_applyConfigChange`
    // -----------------------------------------------------------------

    function _applyConfigChange(bytes32 fieldId, bytes memory newValue) internal override {
        if (fieldId == bytes32("cdp.affiliate_fee_max")) {
            uint256 v = abi.decode(newValue, (uint256));
            if (v > MembraneConstants.MAX_AFFILIATE_FEE) {
                revert AffiliateFeeAboveCap(v, MembraneConstants.MAX_AFFILIATE_FEE);
            }
            affiliateFeeMax = v;
        } else if (fieldId == bytes32("cdp.debt_minimum")) {
            debtMinimum = abi.decode(newValue, (uint256));
        } else if (fieldId == bytes32("cdp.liquidation_stat_limit")) {
            liquidationStatLimit = abi.decode(newValue, (uint256));
        } else if (fieldId == bytes32("cdp.base_interest_rate")) {
            uint256 v = abi.decode(newValue, (uint256));
            if (v > MembraneConstants.MAX_INTEREST_RATE_BPS) revert AffiliateFeeAboveCap(v, MembraneConstants.MAX_INTEREST_RATE_BPS);
            ratesConfig.baseInterestRate = v;
            emit RatesConfigUpdated(ratesConfig.baseInterestRate, ratesConfig.maxAdaptiveRate, ratesConfig.minAdaptiveRate);
        } else if (fieldId == bytes32("cdp.max_adaptive_rate")) {
            uint256 v = abi.decode(newValue, (uint256));
            if (v > MembraneConstants.MAX_INTEREST_RATE_BPS) revert AffiliateFeeAboveCap(v, MembraneConstants.MAX_INTEREST_RATE_BPS);
            ratesConfig.maxAdaptiveRate = v;
            emit RatesConfigUpdated(ratesConfig.baseInterestRate, ratesConfig.maxAdaptiveRate, ratesConfig.minAdaptiveRate);
        } else if (fieldId == bytes32("cdp.min_adaptive_rate")) {
            uint256 v = abi.decode(newValue, (uint256));
            if (v > MembraneConstants.MAX_INTEREST_RATE_BPS) {
                revert AffiliateFeeAboveCap(v, MembraneConstants.MAX_INTEREST_RATE_BPS);
            }
            ratesConfig.minAdaptiveRate = v;
            emit RatesConfigUpdated(ratesConfig.baseInterestRate, ratesConfig.maxAdaptiveRate, ratesConfig.minAdaptiveRate);
        } else if (fieldId == bytes32("cdp.adjustment_speed")) {
            // REMEDIATION (CDP-rates-smoothing): governance-tunable
            // exponential-smoothing decay coefficient. Higher = faster
            // convergence to destination; 0 disables smoothing (jump
            // direct to destination).
            ratesConfig.adjustmentSpeed = abi.decode(newValue, (uint256));
        } else {
            revert UnknownConfigField(fieldId);
        }
    }

}
