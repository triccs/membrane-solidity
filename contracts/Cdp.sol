// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import {MembraneAccessControl} from "./lib/AccessControl.sol";
import {MembraneConstants} from "./lib/Constants.sol";
import {MembraneMath} from "./lib/Math.sol";
import {MembraneDeploymentDefaults} from "./lib/DeploymentDefaults.sol";
import {CdpInternal} from "./lib/CdpInternal.sol";
import {CdpFixedRate} from "./lib/CdpFixedRate.sol";
import {CdpInvariants} from "./invariants/CdpInvariants.sol";
import {Tokenfactory, IMintableBurnableERC20} from "./lib/Tokenfactory.sol";

import {Collateral} from "./Collateral.sol";
import {Debt} from "./Debt.sol";
import {SystemDiscounts} from "./SystemDiscounts.sol";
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
import {IDeployableVenue} from "./interfaces/IDeployableVenue.sol";
import {AssetFreezeList} from "./lib/AssetFreezeList.sol";
import {SeizureTransfer} from "./lib/SeizureTransfer.sol";
import {ISellWallRouter} from "./interfaces/ISellWallRouter.sol";
import {IPositionCustody} from "./lib/PositionCustody.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";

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
///         - Parity D — `rates.rs` structural shell ported via
///           `_accruePosition` and `RateSegment.rate` is now populated
///           by `CdpInternal.computeBorrowRate`.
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

contract Cdp is MembraneAccessControl, ReentrancyGuard, ICdpAuctionShortfallHandler, ICdpView {

    // -----------------------------------------------------------------
    // Constants — cdp.qnt:35-40
    // -----------------------------------------------------------------

    /// @notice cdp.qnt:35 — per-user position cap.
    uint256 public constant MAX_POSITIONS_AMOUNT = 9;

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
    ///         list). Fixed-rate segments never merge, so without a bound a
    ///         position owner could accumulate an unbounded number of segments;
    ///         since every debt-touching path — including the permissionless
    ///         `liquidate()` — is O(segments), a large enough count pushes
    ///         `liquidate()` past the block gas limit and makes the position
    ///         permanently unliquidatable (socialized bad debt). 64 is far above
    ///         any legitimate usage (each segment is a distinct fixed-rate
    ///         borrow); an owner at the cap can repay to pop segments (LIFO) or
    ///         wait for natural fixed→variable expiry before borrowing more.
    uint256 public constant MAX_RATE_SEGMENTS_PER_POSITION = 64;

    /// @notice REMEDIATION (Stream 4 / DV-5) — gas budget for
    ///         `IDeployableVenue.retrievableCdt` (VIEW). A 150k allowance
    ///         catches venues that try to gas-grief the cascade in the
    ///         view-call lane.
    uint32 public constant VENUE_VIEW_GAS_LIMIT = 150_000;

    /// @notice REMEDIATION (Stream 4 / DV-5) — gas budget for
    ///         `IDeployableVenue.repayUserDebt` (MUTATING). A 500k
    ///         allowance is enough for an ERC20 transfer + bookkeeping
    ///         on the venue side; venues that exceed it are marked failed.
    uint32 public constant VENUE_CALL_GAS_LIMIT = 500_000;

    /// @notice REMEDIATION (Stream 4 / DV-5) — minimum gas left in the
    ///         outer call frame before invoking a venue. Ensures the
    ///         rest of the liquidation cascade (collateral seizure,
    ///         bad-debt routing) still has headroom even if a venue
    ///         eats its full allowance.
    uint32 public constant VENUE_LIQ_MIN_RESERVE_GAS = 300_000;

    /// @notice REMEDIATION (Stream 4 / DV-2) — duration of the GLOBAL
    ///         ban placed on a venue after its first failed liquidation
    ///         (revert on retrievableCdt, revert on repayUserDebt, or
    ///         silent zero-delta transfer). 1 day is long enough for a
    ///         buggy venue to be patched / users to deregister, short
    ///         enough that a transient venue outage doesn't permanently
    ///         block its users from CDT yield.
    uint32 public constant VENUE_BAN_DURATION = 1 days;

    // -----------------------------------------------------------------
    // Types — cdp.qnt:84-156
    // -----------------------------------------------------------------

    /// @notice Mirrors `SupplyCap` cdp.qnt:84-89.
    /// @dev    `cap` is interpreted as MAX SHARE OF BASKET (DECIMAL_FRACTIONAL).
    ///         Rust `risk_engine.rs:154-207` enforces `current / basketTotal <=
    ///         supply_cap_ratio`. To preserve UX with the existing test surface
    ///         we additionally accept a `cap` value > 1e18 as an "absolute"
    ///         supply ceiling (see `_enforceSupplyCap`).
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

    /// @notice Liquidation propagation snapshot — cdp.qnt:144-156.
    ///         Per Translation Rule 4 the engine call is synchronous on EVM,
    ///         so the `active` flag is informational only.
    struct LiquidationPropagation {
        address targetOwner;
        uint256 targetPositionId;
        address caller;
        uint256 totalRepaid;
        bool active;
    }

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

    /// @notice REMEDIATION (Stream 4 / DV-1) — per-position deployment
    ///         venue pointer. Each entry is a contract implementing
    ///         `IDeployableVenue`. `deployedAmount` is informational only;
    ///         the protocol uses balance-delta accounting on recall, so
    ///         it does NOT trust this value when computing debt offsets.
    /// @dev    Rust ref: `DeploymentVenue` (positions.rs) +
    ///         `liquidations.rs:600-689`.
    struct DeploymentVenue {
        address venue;          // implements IDeployableVenue
        uint256 deployedAmount; // CDT the user reports having sent there (informational)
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
        // REMEDIATION (Stream 4 / DV-1): per-position list of external
        // contracts holding this owner's CDT. Bounded at
        // MAX_DEPLOYMENT_VENUES_PER_POSITION (=3) so the linear scan in
        // `_step1_5_venueRecall` is O(constant).
        DeploymentVenue[] deployedTo;
    }

    mapping(uint256 => StoredPosition) internal _positions;

    /// @notice Per-position affiliations.
    mapping(uint256 => AffiliateData[]) internal _affiliations;

    /// @notice Liquidation in-flight propagation (cdp.qnt:144-156). Set by
    ///         `liquidate()` and cleared on cascade settle.
    LiquidationPropagation public repayPropagation;

    /// @notice Per-asset rate assurance snapshot — mirrors
    ///         `collateral_rate_assurance` storage in cdp.qnt:204.
    mapping(bytes32 => uint256) public collateralRateAssurance;

    /// @notice Affiliate-fee max (DECIMAL_FRACTIONAL). Set by config; must be
    ///         ≤ MAX_AFFILIATE_FEE.
    uint256 public affiliateFeeMax;

    /// @notice Liquidation-fee bp (DECIMAL_FRACTIONAL). Must be ≤ MAX_LIQ_FEE.
    uint256 public liqFee;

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

    /// @notice Per-denom ERC20 mapping for collateral pull/push.
    /// @dev    Tokenfactory denom-keyed transfers on CosmWasm map to
    ///         per-asset ERC20s on EVM. Owner registers each denom → ERC20
    ///         pair via `setAssetToken`. `deposit`, `withdraw`, `repay`,
    ///         and `closePosition` use this to move actual tokens.
    mapping(bytes32 => IERC20) public assetToken;

    // -----------------------------------------------------------------
    // Collateral custody isolation (net-new; PORT NOTE: no Quint parity)
    // -----------------------------------------------------------------
    // A "custodied" denom is held per-position in its own EIP-1167
    // minimal-proxy clone instead of the shared CDP pool, so an issuer freeze
    // (e.g. Circle blacklisting an address) freezes only that one position's
    // funds. All state below is dormant until governance wires
    // `usdcCustodyImpl` + `setCustodiedDenom`, so existing (pooled) behavior
    // is unchanged.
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

    /// @notice Denoms routed to per-position clones instead of the pool.
    ///         AUTHORITATIVE: there is no longer a single canonical custodied
    ///         denom shadowing this map.
    mapping(bytes32 => bool) public isCustodiedDenom;

    /// @notice Enumeration of the denoms for which {isCustodiedDenom} is true,
    ///         so freeze checks can iterate instead of consulting a singleton.
    ///         Kept in sync by {setCustodiedDenom}; order is not meaningful.
    bytes32[] public custodiedDenoms;

    /// @notice denom ⇒ 1-based index into {custodiedDenoms} (0 = absent).
    mapping(bytes32 => uint256) private _custodiedDenomIdx;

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

    /// @notice Per-asset "current adaptive rate" snapshot. Rust
    ///         `Rates.current_adaptive_rate[i]` (rates.rs:386-389).
    /// @dev    The map is LIVE — populated by `_refreshAdaptiveRate(denom)`
    ///         on the `increaseDebt` rate-recomputation path. DESTINATION
    ///         SWAP (W1 Stage 3, 2026-07-21 — HP-35 / HP-35b): the destination
    ///         is the AVOIDANCE RATE read from the wired
    ///         `IAvoidanceRateSource` (or `ratesConfig.baseInterestRate`
    ///         when unwired), clamped to [min, max] then exponentially
    ///         smoothed. The prior §4 Disco/lending-pool comparative-rate
    ///         averaging is deleted.
    mapping(bytes32 => uint256) public currentAdaptiveRate;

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

    /// @notice Fixed-rate + peg-debt caps and bucket-amount ledger.
    /// @dev    REMEDIATION (Stream 3 / fixed-rate + peg-debt port).
    ///         Rust ref: `positions.rs:2972-2988` (defaults) +
    ///         `debt_manager.rs:479-483` (apply_delta_to_caps).
    ///
    ///         USER-LOCKED DIVERGENCE: Rust caps each of the three
    ///         duration buckets at `Decimal::one()` (= 100% per bucket).
    ///         The Solidity port collapses that to a single basket-wide
    ///         `totalCap = 20e16` (20% of total debt) enforced at
    ///         `increaseDebt` time across BOTH regular and peg fixed
    ///         rates (`CdpFixedRate.fixedRateAggregateCapHolds`).
    ///
    ///         The struct still carries per-bucket `amount` counters
    ///         because the rollover / accrual math reads them; only the
    ///         per-bucket `cap` field is dead (kept for ABI loose-
    ///         coupling with the Rust types). Seeded by the constructor
    ///         via `CdpFixedRate.defaultFixedRateCaps()`.
    CdpFixedRate.FixedRateCaps public fixedRateCaps;

    /// @notice Wired Transmuter contract for the peg-debt swap (CDT→USDC).
    /// @dev    Set via `setTransmuterForPeg(address)` (owner-only). When
    ///         `address(0)`, `increaseDebt(...,pegDebt=true,...)` reverts
    ///         with `TransmuterNotWired`. Mirrors Rust
    ///         `positions.rs:1438-1442` (`config.transmuter_addr.is_none()`
    ///         check on the peg path).
    ITransmuterPegSwap public transmuterForPeg;

    /// @notice Per-asset last-refresh timestamp for the adaptive rate.
    /// @dev    REMEDIATION (CDP-rates-smoothing): the exponential-smoothing
    ///         port (`CdpInternal.adaptiveSmoothRate`) needs `time_elapsed`
    ///         between refreshes. We stamp this on every `_refreshAdaptiveRate`
    ///         call. Bootstrap: a zero entry means "never refreshed"; the
    ///         smoothing routine jumps straight to the destination rate
    ///         (rates.rs:71-75).
    mapping(bytes32 => uint64) public rateLastAccruedAt;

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

    /// @notice HP-41 — SET-ONCE authorized writer of deposit-voted supply
    ///         caps (the `DiscoCapVoting` contract). While unwired
    ///         (`address(0)`) the voted-cap seam reverts; caps are then only
    ///         settable by the owner via `registerSupplyCap`. PORT-ONLY (N4):
    ///         docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md §A7 HP-41.
    address public supplyCapVoter;

    /// @notice REMEDIATION (Stream 4 / DV-2) — global venue ban registry.
    ///         A venue is banned protocol-wide (not per-position) when it
    ///         fails a liquidation recall: reverts in either
    ///         `retrievableCdt` or `repayUserDebt`, or accepts the call
    ///         but transfers zero CDT. WHY GLOBAL: a venue that misbehaves
    ///         for one user is overwhelmingly likely to misbehave for all
    ///         — buggy code, drained reserves, or actively malicious. The
    ///         ban runs for `VENUE_BAN_DURATION` (1 day) from the failure
    ///         timestamp; subsequent liquidations skip the venue without
    ///         burning gas. Registration also rejects banned venues. After
    ///         the ban expires the venue can be re-registered (so a
    ///         transient outage doesn't permanently exile a legitimate
    ///         yield vault). Storage is `uint64` — `block.timestamp + 1 day`
    ///         fits easily.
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
    error CustodyConfigInvalid(bytes32 denom);
    error NoUsdcCustody(uint256 positionId);
    /// @notice {probeFrozen} was asked about a denom the position does not hold.
    ///         The lever only ever speaks about real collateral of a real
    ///         position — never an arbitrary (position, denom) pair.
    error DenomNotPositionCollateral(uint256 positionId, bytes32 denom);
    /// @notice {probeFrozen} found no address holding the denom for this
    ///         position (custodied denom, but the position owns no clone).
    error NoProbeHolder(uint256 positionId, bytes32 denom);
    error PositionNotFrozen(uint256 positionId);
    error FrozenRoutingRequiresAllFrozen(uint256 positionId);
    error SellWallSlippage(uint256 received, uint256 minOut);
    error PositionNotFound(uint256 positionId);
    error TooManyPositions();
    error EmptyFunds();
    error AssetNotInBasket(bytes32 denom);
    error NotPositionOwner();
    error InsolventAfterAction();
    error DebtBelowMinimum(uint256 debt);
    error DebtCapExceeded();
    error AmountAboveDebt(uint256 amount, uint256 debt);
    error CollateralRateAssuranceFailed(bytes32 asset, uint256 expected, uint256 actual);
    error LiqFeeAboveCap(uint256 attempted, uint256 cap);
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
    error AssetTokenNotSet(bytes32 denom);
    error PriceUnsafe(bytes32 asset);
    error LiquidationGraceActive(uint256 nowTs, uint256 graceEnds);
    error SupplyCapExceeded(bytes32 asset, uint256 current, uint256 cap);
    error WrongBorrowAsset(bytes32 expected, bytes32 supplied);
    error DuplicateAsset(bytes32 asset);
    /// @notice REMEDIATION (Phase O Stream 4 / Invariant B): a state-mutating
    ///         operation left a position under-collateralized when measured
    ///         from scratch against live oracle prices and current max-LTVs.
    error PositionUnsolventPostOp(uint256 positionId, uint256 debtUsd, uint256 backedUsd);

    /// @notice Stream 3 fixed-rate port — caller mixed `pegDebt=true` with
    ///         an exclusive flag (`mintToAddr`, deployment intent, or a
    ///         non-empty regular-pool split). Mirrors Rust mutual-exclusion
    ///         check (`positions.rs:1430-1443`).
    error PegDebtMutualExclusion();

    /// @notice Stream 3 fixed-rate port — the aggregate fixed-rate share
    ///         across regular + peg pools (1m + 3m + 6m) would exceed
    ///         the basket-wide ceiling (`fixedRateCaps.totalCap`, 20% by
    ///         default).
    error FixedRateCapExceeded();

    /// @notice Stream 3 fixed-rate port — peg-debt path attempted with no
    ///         Transmuter wired. Mirrors Rust `positions.rs:1438-1442`.
    error TransmuterNotWired();

    /// @notice Stream 3 fixed-rate port — segment-amount accounting drift
    ///         detected by `_assertFixedRateLedgerAlignment`. The sum of
    ///         per-segment fixed amounts across all positions must equal
    ///         the bucket `amount` fields. We check on the touched position
    ///         only (O(segments) per call) rather than iterating the whole
    ///         position set.
    error FixedRateLedgerMismatch();

    /// @notice REMEDIATION (Stream 4 / DV-1): position already holds the
    ///         maximum number of deployment-venue pointers
    ///         (`MAX_DEPLOYMENT_VENUES_PER_POSITION = 3`).
    error TooManyDeploymentVenues(uint8 limit);
    error TooManyRateSegments(uint256 count, uint256 limit);
    /// @notice REMEDIATION (Stream 4 / DV-1): venue is already registered
    ///         against this position. Deregister first to update.
    error VenueAlreadyRegistered(address venue);
    /// @notice REMEDIATION (Stream 4 / DV-1): venue lookup miss in the
    ///         position's `deployedTo[]` array.
    error VenueNotRegistered(address venue);
    /// @notice REMEDIATION (Stream 4 / DV-4): registration probe found
    ///         the venue exposes zero retrievable CDT for this user (or
    ///         reverted). Prevents bogus pointers bloating `deployedTo[]`.
    error VenueHasNoFunds(address venue);
    /// @notice `setAvoidanceRateSource` called after the source was wired.
    error AvoidanceRateSourceAlreadyWired();
    /// @notice `setSupplyCapVoter` called after the voter was wired (HP-41).
    error SupplyCapVoterAlreadyWired();
    /// @notice `setVotedSupplyCap` called by a non-`supplyCapVoter` (HP-41).
    error NotSupplyCapVoter(address caller);
    /// @notice A cap write exceeded the overflow-sanity bound (HP-41 (c)). Not
    ///         an economic ceiling — reaching this means a bug or a compromised
    ///         cap writer, never a legitimate risk decision.
    error SupplyCapAboveSanityBound(uint256 cap, uint256 bound);
    /// @notice REMEDIATION (Stream 4 / DV-2): venue is currently under
    ///         the post-failure global ban. Try again after `untilTimestamp`.
    error VenueGloballyBanned(address venue, uint64 untilTimestamp);

    // -----------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------

    event Deposit(address indexed owner, uint256 indexed positionId, bytes32 asset, uint256 amount);
    event Withdraw(address indexed owner, uint256 indexed positionId, bytes32 asset, uint256 amount);
    event DebtIncreased(address indexed owner, uint256 indexed positionId, bytes32 asset, uint256 amount);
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
    event AssetTokenUpdated(bytes32 indexed denom, address indexed previous, address indexed current);
    event RatesConfigUpdated(uint256 baseRate, uint256 maxRate, uint256 minRate);
    event AvoidanceRateSourceSet(address indexed source);
    event SupplyCapVoterSet(address indexed voter);
    event VotedSupplyCapApplied(bytes32 indexed denom, uint256 cap);

    /// @notice Emitted when an owner grants or revokes a position operator.
    /// @dev    PORT-ONLY periphery-enablement (position operators) — no Rust
    ///         counterpart; excluded from parity audits. Owner-approved 2026-07-06.
    event PositionOperatorSet(address indexed owner, address indexed operator, bool approved);

    // USDC blacklist isolation (net-new)
    event UsdcCustodyImplUpdated(address indexed previous, address indexed current);
    event CustodiedDenomUpdated(bytes32 indexed denom, bool custodied);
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
    /// @notice REMEDIATION (Stream 4 / DV-1).
    event DeploymentVenueDeregistered(uint256 indexed positionId, address indexed venue);
    /// @notice REMEDIATION (Stream 4 / DV-2). Emitted by the engine-only
    ///         `markVenueLiquidationFailed` path.
    event VenueLiquidationFailed(uint256 indexed positionId, address indexed venue, uint64 bannedUntil);
    /// @notice REMEDIATION (Stream 4 / DV-3). Emitted by the engine-only
    ///         `applyVenueRecall` path AFTER the balance-delta debt offset.
    event VenueRecallSucceeded(uint256 indexed positionId, address indexed venue, uint256 amountRecalled);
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
        uint256 liqFee;
        uint256 affiliateFeeMax;
        uint256 debtMinimum;
        uint256 liquidationStatLimit;
        uint256 baseInterestRate;
        uint256 maxAdaptiveRate;
    }

    constructor(ConstructorParams memory p) {
        _initAccessControl(p.owner, p.governance);
        if (p.liqFee > MembraneConstants.MAX_LIQ_FEE) {
            revert LiqFeeAboveCap(p.liqFee, MembraneConstants.MAX_LIQ_FEE);
        }
        if (p.affiliateFeeMax > MembraneConstants.MAX_AFFILIATE_FEE) {
            revert AffiliateFeeAboveCap(p.affiliateFeeMax, MembraneConstants.MAX_AFFILIATE_FEE);
        }
        collateral = Collateral(p.collateral);
        debtContract = Debt(p.debtContract);
        systemDiscounts = SystemDiscounts(p.systemDiscounts);
        oracle = IOracleMin(p.oracle);
        liqFee = p.liqFee;
        affiliateFeeMax = p.affiliateFeeMax;
        // Deploy default: 0 is the sentinel for "use the protocol default"
        // (MembraneDeploymentDefaults.DEBT_MINIMUM, ~$100 — sized above Ethereum
        // gas so liquidation stays economical). Keep this in step with the
        // LiquidationEngine's `liqDebtMinimum`, which defaults to the same value.
        debtMinimum = p.debtMinimum == 0 ? MembraneDeploymentDefaults.DEBT_MINIMUM : p.debtMinimum;
        liquidationStatLimit = p.liquidationStatLimit;
        currentPositionId = 1;

        // [Stream 3 fixed-rate port] Seed `fixedRateCaps` with the Rust
        // default multipliers (1.1× / 1.3× / 1.7×) and the Solidity-
        // divergent aggregate `totalCap = 20%`. See storage NatSpec.
        // Rust ref: positions.rs:2972-2988.
        fixedRateCaps = CdpFixedRate.defaultFixedRateCaps();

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
            // smoothing (rate jumps direct to destination).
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

    /// @notice Register the ERC20 for a Tokenfactory denom. Owner-only.
    /// @dev    Required before `deposit / withdraw / repay / closePosition`
    ///         can move that denom's funds. Audit C-1 / C-2 / C-5. NOT
    ///         folded into `initialize` — this is per-asset onboarding,
    ///         not cross-organ wiring (Stream 1 territory).
    function setAssetToken(bytes32 denom, address token) external onlyOwner {
        address prev = address(assetToken[denom]);
        assetToken[denom] = IERC20(token);
        emit AssetTokenUpdated(denom, prev, token);
    }

    // -----------------------------------------------------------------
    // Collateral custody isolation — config (net-new; owner-only)
    // -----------------------------------------------------------------

    /// @notice Set the EIP-1167 implementation new custody clones point at.
    ///         Only affects clones minted AFTER this call — existing clones
    ///         are immutable.
    function setUsdcCustodyImpl(address impl) external onlyOwner {
        address prev = usdcCustodyImpl;
        usdcCustodyImpl = impl;
        emit UsdcCustodyImplUpdated(prev, impl);
    }

    /// @notice Designate `denom` as custodied (held per-position in a clone)
    ///         or pooled. The denom must have its ERC20 wired via
    ///         `setAssetToken` first.
    /// @dev    Each denom stands alone: enabling one no longer overwrites (and
    ///         disabling one no longer erases) any other denom's custodied
    ///         status. {isCustodiedDenom} is the single source of truth and
    ///         {custodiedDenoms} is its enumeration. Idempotent — re-setting
    ///         the current value only re-emits.
    function setCustodiedDenom(bytes32 denom, bool on) external onlyOwner {
        if (on && address(assetToken[denom]) == address(0)) revert CustodyConfigInvalid(denom);
        if (isCustodiedDenom[denom] != on) {
            isCustodiedDenom[denom] = on;
            if (on) {
                custodiedDenoms.push(denom);
                _custodiedDenomIdx[denom] = custodiedDenoms.length; // 1-based
            } else {
                uint256 slot = _custodiedDenomIdx[denom];
                if (slot != 0) {
                    uint256 last = custodiedDenoms.length;
                    if (slot != last) {
                        bytes32 moved = custodiedDenoms[last - 1];
                        custodiedDenoms[slot - 1] = moved;
                        _custodiedDenomIdx[moved] = slot;
                    }
                    custodiedDenoms.pop();
                    _custodiedDenomIdx[denom] = 0;
                }
            }
        }
        emit CustodiedDenomUpdated(denom, on);
    }

    /// @notice Number of denoms currently routed to per-position custody.
    function custodiedDenomCount() external view returns (uint256) {
        return custodiedDenoms.length;
    }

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

    /// @notice Deploy (idempotently) the custody clone for an EXISTING
    ///         position and return its address, so the depositor can approve
    ///         the clone before a custodied deposit. The first custodied
    ///         deposit therefore follows a two-step flow: create the position
    ///         (with any asset) → `ensureUsdcCustody` → approve the clone →
    ///         deposit. Permissionless: deploying a clone is harmless.
    /// @dev    LEGACY NAME kept for the published ABI. ONE clone serves the
    ///         position for EVERY custodied denom, so this is called at most
    ///         once per position regardless of how many denoms are custodied.
    ///
    ///         DELIBERATE OVERRIDE OF `CUSTODY_VALUE_FLOOR`. This is the
    ///         EXPLICIT opt-in: the caller is ASKING to be isolated, so it
    ///         force-promotes and does NOT consult the floor. Two reasons it is
    ///         not a plain `_reconcileCustody` trigger:
    ///           - the published two-step UX depends on getting a real clone
    ///             address back BEFORE any custodied collateral exists, i.e.
    ///             while the position is necessarily under the floor. A
    ///             floor-respecting version returns address(0) there and the
    ///             caller approves the zero address;
    ///           - isolation is the SAFE direction. The floor exists to stop
    ///             dust from minting clones automatically, not to forbid a user
    ///             who wants isolation from having it.
    ///         The automatic, floor-driven promote/demote runs on the
    ///         deposit / withdraw / close paths — see {_reconcileCustody}.
    ///
    ///         A force-isolated position that later falls below the floor IS
    ///         demoted by the next deposit/withdraw/close, so this cannot be
    ///         used to permanently pin a dust clone in circulation.
    function ensureUsdcCustody(uint256 positionId) external returns (address clone) {
        if (!_positions[positionId].exists) revert PositionNotFound(positionId);
        return address(_custodyFor(positionId));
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

    // REMEDIATION (Phase O Stream 3.D — `setCpcTargetCreditPrice` deletion).
    // The CPC peg target is now the compile-time `CPC_TARGET_CREDIT_PRICE`
    // constant. Prior NatSpec preserved on the constant declaration above.

    // REMEDIATION (Stream 3.D revert — autonomous-freeze flag deletion).
    // `tryClearBasketFreeze`, `_assertCollateralRateAlignmentExternal`,
    // and the try/catch wrapper around `_assertCollateralRateAlignment`
    // are deleted. Invariant breaches now revert the current tx; nothing
    // persists. There is therefore nothing to "clear".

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
    ///         `current` / `debt_total` accounting.
    function setVotedSupplyCap(bytes32 denom, uint256 cap) external {
        if (msg.sender != supplyCapVoter) revert NotSupplyCapVoter(msg.sender);
        if (cap > MembraneConstants.SUPPLY_CAP_SANITY_BOUND) {
            revert SupplyCapAboveSanityBound(cap, MembraneConstants.SUPPLY_CAP_SANITY_BOUND);
        }
        _writeSupplyCap(denom, cap);
        emit VotedSupplyCapApplied(denom, cap);
    }

    /// @dev Upsert a supply cap for `denom` — new caps start with zeroed
    ///      `current`/`debt_total`; existing caps update only the `cap` field.
    function _writeSupplyCap(bytes32 denom, uint256 cap) internal {
        if (supplyCapIndex[denom] == 0) {
            supplyCaps.push(SupplyCap({asset_denom: denom, cap: cap, current: 0, debt_total: 0}));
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
            // HYBRID ROUTING (custody floor): the clone is used only when the
            // position is ALREADY isolated — the depositor approved that clone,
            // so `pullIn` works. A custodied denom on a NOT-yet-isolated
            // position (first deposit, or one still under CUSTODY_VALUE_FLOOR)
            // pulls into the shared pool under the ordinary "approve the Cdp"
            // flow. Minting a clone here instead would defeat the floor: every
            // dust deposit would create a permanent, EIP-6780-undestroyable
            // clone. STEP 2.5 below promotes and migrates the pooled funds once
            // the position is actually worth isolating.
            uint256 credited;
            address existingClone = isCustodiedDenom[f.denom] ? custodyOf[finalPositionId] : address(0);
            if (existingClone != address(0)) {
                credited = IPositionCustody(existingClone).pullIn(address(token), msg.sender, f.amount);
            } else {
                uint256 balBefore = token.balanceOf(address(this));
                Tokenfactory.pull(token, msg.sender, address(this), f.amount);
                credited = token.balanceOf(address(this)) - balBefore;
            }
            if (credited == 0) revert ZeroAmount();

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

        // [STEP 2.5: custody reconciliation — promote across the floor.]
        // Physical-only (see {_reconcileCustody}): moves tokens between the
        // shared pool and the position's clone without touching any accounting,
        // so it is safe to run before the alignment and solvency asserts below.
        _reconcileCustody(finalPositionId, p);
        // [/STEP 2.5]

        // [STEP 3: rate-assurance]
        _assertCollateralRateAlignment();
        // [/STEP 3]

        // [STEP 4: Invariant B — post-op per-position solvency.]
        _assertPositionSolventPostOp(p);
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
            address wClone = isCustodiedDenom[funds[i].denom] ? custodyOf[positionId] : address(0);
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
        uint256[] memory prices = _resolvePrices(p);
        if (CdpInternal.insolvent(_loadMemPosition(p), prices)) {
            revert InsolventAfterAction();
        }
        // [/STEP 5]

        _assertCollateralRateAlignment();

        // [STEP 6: Invariant B — post-op per-position solvency.]
        _assertPositionSolventPostOp(p);
    }

    // -----------------------------------------------------------------
    // Action — IncreaseDebt (cdp.qnt:603-641)
    // -----------------------------------------------------------------

    /// @notice Mint additional CDT against the position. Audit C-3 / parity
    ///         C-5 — internal oracle, asset circuit-breaker per touched
    ///         collateral.
    function increaseDebt(uint256 positionId, bytes32 borrowAsset, uint256 amount)
        external
        nonReentrant
        notFrozen
    {
        if (amount == 0) revert ZeroAmount();
        StoredPosition storage p = _positions[positionId];
        // PORT-ONLY periphery-enablement (position operators): owner OR an
        // approved operator may borrow; CDT is minted to the OWNER below
        // (never the operator). No Rust counterpart; excluded from parity
        // audits. Owner-approved 2026-07-06.
        if (!p.exists || !_authorizedFor(p.owner)) revert PositionNotFound(positionId);

        // [STEP 1: enforce per-position single-borrow-asset]
        // The simplified port stores `borrowAsset` on the position so
        // closePosition can decrement the right per-asset ledger (M-7).
        if (p.borrowAsset == bytes32(0)) {
            p.borrowAsset = borrowAsset;
        } else if (p.borrowAsset != borrowAsset) {
            revert WrongBorrowAsset(p.borrowAsset, borrowAsset);
        }
        // [/STEP 1]

        // [STEP 2: §3 borrow cap during onboarding window]
        if (address(collateral) != address(0)) {
            collateral.requireBorrowAllowed(
                borrowAsset,
                totalBorrowedAgainstAsset[borrowAsset],
                amount,
                _lentIntoTranche(borrowAsset)
            );
        }
        // [/STEP 2]

        // [STEP 3: parity C-5 — circuit-breaker on every position asset]
        // Mirror Rust `check_assets_not_frozen` in `positions.rs:1456-1462`.
        for (uint256 i = 0; i < p.collateral_assets.length; ++i) {
            _requirePriceSafe(p.collateral_assets[i].asset_denom);
        }
        // [/STEP 3]

        // [STEP 4: accrue per-position interest before the segment push]
        // Rust `positions.rs:1465`: `accrue(position)` first so the new
        // segment's rate snapshot reflects current adaptive state.
        _accruePosition(p);
        // [/STEP 4]

        // [STEP 5: compute the segment's rate snapshot]
        // Audit parity C-1 — RateSegment.rate is no longer hard-coded
        // to zero. We compute the per-position effective rate using
        // CdpInternal.computeBorrowRate.
        uint256 segmentRate = _positionEffectiveRate(p);
        //
        // REMEDIATION (Major-M-8): rate_segments was unbounded.
        //
        // [STEP 5a: merge same-rate borrows into the tail segment]
        // WHY: every prior `increaseDebt` pushed a fresh `RateSegment`,
        // even when the computed rate matched the last entry. With
        // repeated borrows the array grows linearly until
        // `_accruePosition` / `closePosition` / `totalPositionDebt`
        // run out of gas. The Rust path merges variable-rate adds into
        // the existing variable segment (`debt_manager.rs:342-350`,
        // `create_segments_from_split`) — the segment count is bounded
        // by the number of distinct rate regimes the position has seen,
        // not by the number of borrows. Segments are append-only in
        // chronological order so only the tail can be merged; an
        // O(1) length-1 check is sufficient.
        uint256 segLen = p.rate_segments.length;
        if (
            segLen > 0
                && p.rate_segments[segLen - 1].rate == segmentRate
                && p.rate_segments[segLen - 1].fixedRate.end.endTime == 0
        ) {
            p.rate_segments[segLen - 1].amount += amount;
        } else {
            p.rate_segments.push();
            CdpInternal.RateSegment storage newSeg = p.rate_segments[p.rate_segments.length - 1];
            newSeg.amount = amount;
            newSeg.rate = segmentRate;
            // Variable segment: leave newSeg.fixedRate as default-zeroed
            // (endTime == 0 sentinel from `CdpFixedRate.emptyFixedRate()`).
        }
        // [/STEP 5a]
        // [/STEP 5]

        // [STEP 6: solvency + debt-minimum]
        uint256[] memory prices = _resolvePrices(p);
        if (CdpInternal.insolvent(_loadMemPosition(p), prices)) {
            revert InsolventAfterAction();
        }
        uint256 totalDebt = CdpInternal.totalPositionDebt(_loadMemPosition(p));
        if (totalDebt < debtMinimum) revert DebtBelowMinimum(totalDebt);
        // [/STEP 6]

        // [STEP 7: book the new debt + mint CDT]
        // T3: no `creditMinted +=` here — `debtContract.mintBorrow` (below) is
        // the sole writer of the aggregate counter (`cdt_minted`); double-write removed.
        totalBorrowedAgainstAsset[borrowAsset] += amount;
        if (supplyCapIndex[borrowAsset] != 0) {
            supplyCaps[supplyCapIndex[borrowAsset] - 1].debt_total += amount;
        }
        if (address(debtContract) != address(0)) {
            // PORT-ONLY periphery-enablement (position operators): mint to the
            // position OWNER, not msg.sender. Behavior-identical for direct
            // owners (msg.sender == p.owner); for operator calls it routes CDT
            // straight to the owner so an operator never custodies it. No Rust
            // counterpart; excluded from parity audits. Owner-approved 2026-07-06.
            debtContract.mintBorrow(p.owner, amount);
        }
        // [/STEP 7]

        emit DebtIncreased(p.owner, positionId, borrowAsset, amount);

        // [STEP 8: Invariant B — post-op per-position solvency.] The mint
        //         cap check at step 2 uses pre-state; this re-derives from
        //         post-state with LIVE oracle + currentMaxLTV reads.
        _assertPositionSolventPostOp(p);
    }

    // -----------------------------------------------------------------
    // Action — IncreaseDebt (fixed-rate + peg-debt overload)
    // -----------------------------------------------------------------

    /// @notice Stream 3 fixed-rate + peg-debt port — the full-feature
    ///         `increaseDebt` variant. Wraps the legacy 3-arg path with
    ///         a caller-supplied `pegDebt` toggle and a `DebtSplit` that
    ///         partitions the new debt across variable / 1m / 3m / 6m
    ///         buckets in both the regular and peg pools.
    ///
    /// @dev    MUTUAL EXCLUSION:
    ///         - `pegDebt=true` reverts if combined with a regular-pool
    ///           split (`split.variable | oneM | threeM | sixM != 0`).
    ///         - peg + regular splits cannot both be non-empty. If `pegDebt=false`
    ///           the peg-pool fractions must all be zero.
    ///         Mirrors Rust `positions.rs:1430-1443`.
    ///
    /// @dev    FLOW:
    ///         1. Reuse the legacy gates (asset, owner, price-safe).
    ///         2. Accrue interest BEFORE the cap check (drains expired
    ///            fixed segments to variable so the cap is measured
    ///            against the true fixed-share).
    ///         3. Compute the per-position effective rate (used as
    ///            `collateral_weighted_rate` input for fixed-rate
    ///            recalculation, mirroring Rust `rates.rs:881-906`).
    ///         4. Build per-pool segment outcomes via
    ///            `CdpFixedRate.createSegmentsFromSplit`.
    ///         5. Aggregate-cap predicate against
    ///            `totalDebtAfter` (= existing debt + amount).
    ///         6. Append segments to the position arrays.
    ///         7. Solvency / minimum-debt checks.
    ///         8. Mint CDT. If pegDebt, swap to USDC via Transmuter and
    ///            send to msg.sender. CEI: the external Transmuter call
    ///            happens AFTER all state writes (nonReentrant guards
    ///            re-entry).
    ///         9. Apply deltas to `fixedRateCaps` (regular + peg, shared
    ///            pool), bump cross-organ counters, emit event.
    ///        10. Post-op invariant B.
    ///
    /// @custom:cite rates.rs:433-447 — peg rates clone effective rates.
    /// @custom:cite positions.rs:1413-1801 — increase_debt with peg_debt branch.
    /// @custom:cite debt_manager.rs:255-395 — create_segments_from_split.
    function increaseDebt(
        uint256 positionId,
        bytes32 borrowAsset,
        uint256 amount,
        bool pegDebt,
        CdpFixedRate.DebtSplit calldata split
    ) external nonReentrant notFrozen {
        if (amount == 0) revert ZeroAmount();
        StoredPosition storage p = _positions[positionId];
        // PORT-ONLY periphery-enablement (position operators): owner OR an
        // approved operator may borrow; CDT (or transmuted USDC on the peg
        // path) is routed to the OWNER below (never the operator). No Rust
        // counterpart; excluded from parity audits. Owner-approved 2026-07-06.
        if (!p.exists || !_authorizedFor(p.owner)) revert PositionNotFound(positionId);

        // [STEP 1: mutual exclusion]
        //   - peg path forbids a regular-pool split (Rust:1430-1443).
        //   - non-peg path forbids any peg-pool fractions.
        //   - peg path requires a wired Transmuter (Rust:1438-1442).
        {
            uint256 regularSplitSum = split.variable + split.oneM + split.threeM + split.sixM;
            uint256 pegSplitSum = split.pegVariable + split.pegOneM + split.pegThreeM + split.pegSixM;
            if (pegDebt) {
                if (regularSplitSum != 0) revert PegDebtMutualExclusion();
                if (address(transmuterForPeg) == address(0)) revert TransmuterNotWired();
            } else {
                if (pegSplitSum != 0) revert PegDebtMutualExclusion();
            }
        }
        // [/STEP 1]

        // [STEP 2: enforce per-position single-borrow-asset]
        if (p.borrowAsset == bytes32(0)) {
            p.borrowAsset = borrowAsset;
        } else if (p.borrowAsset != borrowAsset) {
            revert WrongBorrowAsset(p.borrowAsset, borrowAsset);
        }
        // [/STEP 2]

        // [STEP 3: onboarding-window borrow cap]
        if (address(collateral) != address(0)) {
            collateral.requireBorrowAllowed(
                borrowAsset,
                totalBorrowedAgainstAsset[borrowAsset],
                amount,
                _lentIntoTranche(borrowAsset)
            );
        }
        // [/STEP 3]

        // [STEP 4: per-asset price safety]
        for (uint256 i = 0; i < p.collateral_assets.length; ++i) {
            _requirePriceSafe(p.collateral_assets[i].asset_denom);
        }
        // [/STEP 4]

        // [STEP 5: accrue first so cap measures live state]
        _accruePosition(p);
        // [/STEP 5]

        // [STEP 6: compose new segments via the library (per pool).]
        // Peg and regular debt quote the same weighted adaptive rate
        // (acquisition bump retired — HP-22).
        uint256 segmentRate = _positionEffectiveRate(p);
        uint64 nowTs = uint64(block.timestamp);

        CdpFixedRate.CreatedSegments memory regCreated;
        CdpFixedRate.SegmentDeltas memory regDeltas;
        CdpFixedRate.CreatedSegments memory pegCreated;
        CdpFixedRate.SegmentDeltas memory pegDeltas;

        if (pegDebt) {
            // Peg path: route ALL `amount` through the peg split. If the
            // caller passed zero peg-pool fractions, default to all-variable
            // (matches Rust `positions.rs:1617-1622`).
            uint256 pv = split.pegVariable;
            uint256 p1 = split.pegOneM;
            uint256 p3 = split.pegThreeM;
            uint256 p6 = split.pegSixM;
            if (pv + p1 + p3 + p6 == 0) {
                pv = MembraneConstants.DECIMAL_FRACTIONAL;
            }
            (pegCreated, pegDeltas) = CdpFixedRate.createSegmentsFromSplit(
                fixedRateCaps,
                pv, p1, p3, p6,
                split.rolloverFlags,
                /*isPeg=*/ true,
                amount,
                segmentRate,
                nowTs
            );
        } else {
            // Regular path: route ALL `amount` through the regular split.
            // Default to all-variable on empty split (Rust:1663-1667).
            uint256 v = split.variable;
            uint256 m1 = split.oneM;
            uint256 m3 = split.threeM;
            uint256 m6 = split.sixM;
            if (v + m1 + m3 + m6 == 0) {
                v = MembraneConstants.DECIMAL_FRACTIONAL;
            }
            (regCreated, regDeltas) = CdpFixedRate.createSegmentsFromSplit(
                fixedRateCaps,
                v, m1, m3, m6,
                split.rolloverFlags,
                /*isPeg=*/ false,
                amount,
                segmentRate,
                nowTs
            );
        }
        // [/STEP 6]

        // [STEP 7: aggregate cap predicate]
        // H4: the numerator (`fixedRateCaps.*.amount`) is the BASKET-WIDE fixed
        // total across all positions, so the denominator must also be
        // basket-wide — otherwise a small position is checked against a tiny
        // per-position ceiling while `existing` is global (over-restrictive for
        // small positions; the largest position effectively gates the shared
        // pool). Rust enforces `combined_breakdown(basket) ≤ 20% ×
        // basket.total_all_debt()` (positions.rs:1628-1637). `creditMinted` is
        // the O(1) basket-wide principal counter (the prior comment wrongly
        // assumed the basket-wide measure needed an O(N) scan). `+ amount`
        // mirrors Rust's `total_all_debt() + amount`.
        uint256 totalDebtAfter = creditMinted() + amount;
        if (
            !CdpFixedRate.fixedRateAggregateCapHolds(
                fixedRateCaps, regDeltas, pegDeltas, totalDebtAfter
            )
        ) {
            revert FixedRateCapExceeded();
        }
        // [/STEP 7]

        // [STEP 8: append segments]
        if (pegDebt) {
            _appendCreatedSegments(p.peg_rate_segments, pegCreated, segmentRate);
        } else {
            _appendCreatedSegments(p.rate_segments, regCreated, segmentRate);
        }
        // [/STEP 8]

        // [STEP 9: solvency + min-debt]
        {
            uint256[] memory prices = _resolvePrices(p);
            if (CdpInternal.insolvent(_loadMemPosition(p), prices)) {
                revert InsolventAfterAction();
            }
            uint256 totalDebt = CdpInternal.totalPositionDebt(_loadMemPosition(p));
            if (totalDebt < debtMinimum) revert DebtBelowMinimum(totalDebt);
        }
        // [/STEP 9]

        // [STEP 10: book new debt + apply cap deltas]
        // T3: no `creditMinted +=` here — `debtContract.mintBorrow` (below) is
        // the sole writer of the aggregate counter (`cdt_minted`); double-write removed.
        totalBorrowedAgainstAsset[borrowAsset] += amount;
        if (supplyCapIndex[borrowAsset] != 0) {
            supplyCaps[supplyCapIndex[borrowAsset] - 1].debt_total += amount;
        }
        CdpFixedRate.applyDeltaToCaps(fixedRateCaps, regDeltas);
        CdpFixedRate.applyDeltaToCaps(fixedRateCaps, pegDeltas);
        // [/STEP 10]

        // [STEP 11: mint CDT. peg path mints to THIS contract first; the
        //          Transmuter swap then forwards USDC to msg.sender.
        //          Otherwise mint direct to msg.sender. CEI: state writes
        //          above; external calls (mint + transmute) here.
        //          nonReentrant prevents the Transmuter from re-entering
        //          increaseDebt.]
        if (address(debtContract) != address(0)) {
            // PORT-ONLY periphery-enablement (position operators): the final
            // recipient is the position OWNER, not msg.sender. Non-peg mints
            // straight to the owner; peg mints to this contract and the
            // Transmuter forwards USDC to the owner. Behavior-identical for
            // direct owners (msg.sender == p.owner); for operator calls it
            // routes funds straight to the owner so an operator never
            // custodies them. No Rust counterpart; excluded from parity
            // audits. Owner-approved 2026-07-06.
            address mintTo = pegDebt ? address(this) : p.owner;
            debtContract.mintBorrow(mintTo, amount);
            if (pegDebt) {
                // Approve the Transmuter to pull our freshly-minted CDT.
                IERC20 cdt = IERC20(address(debtContract.cdt()));
                // Reset-then-set to play nicely with USDT-style ERC20s.
                cdt.approve(address(transmuterForPeg), 0);
                cdt.approve(address(transmuterForPeg), amount);
                transmuterForPeg.transmute(true, amount, p.owner);
            }
        }
        // [/STEP 11]

        emit DebtIncreased(p.owner, positionId, borrowAsset, amount);

        // [STEP 12: post-op invariants]
        _assertPositionSolventPostOp(p);
        _assertFixedRateLedgerAlignment(p);
    }

    /// @notice Append the segments produced by
    ///         `CdpFixedRate.createSegmentsFromSplit` to a storage array
    ///         (`rate_segments` or `peg_rate_segments`). Variable segments
    ///         merge into the tail variable segment if one exists at the
    ///         same rate (Rust `debt_manager.rs:342-350`); fixed segments
    ///         always append.
    function _appendCreatedSegments(
        CdpInternal.RateSegment[] storage segments,
        CdpFixedRate.CreatedSegments memory created,
        uint256 variableRate
    ) internal {
        // [Variable bucket: merge if matched tail-variable rate.]
        if (created.variableAmount > 0) {
            uint256 segLen = segments.length;
            if (
                segLen > 0
                    && segments[segLen - 1].rate == variableRate
                    && segments[segLen - 1].fixedRate.end.endTime == 0
            ) {
                segments[segLen - 1].amount += created.variableAmount;
            } else {
                segments.push();
                CdpInternal.RateSegment storage tail = segments[segments.length - 1];
                tail.amount = created.variableAmount;
                tail.rate = variableRate;
                // Default-zeroed fixedRate ⇒ endTime == 0 ⇒ variable.
            }
        }
        // [Fixed buckets: always append a fresh segment per duration.]
        _pushFixedSegment(segments, created.oneMonthAmount, created.oneMonthRate, created.oneMonthEndTime, 1, created.oneMonthRollover);
        _pushFixedSegment(segments, created.threeMonthAmount, created.threeMonthRate, created.threeMonthEndTime, 3, created.threeMonthRollover);
        _pushFixedSegment(segments, created.sixMonthAmount, created.sixMonthRate, created.sixMonthEndTime, 6, created.sixMonthRollover);

        // H2: bound the per-position segment count so `liquidate()` (O(segments))
        // can never be pushed past the block gas limit into un-liquidatability.
        if (segments.length > MAX_RATE_SEGMENTS_PER_POSITION) {
            revert TooManyRateSegments(segments.length, MAX_RATE_SEGMENTS_PER_POSITION);
        }
    }

    function _pushFixedSegment(
        CdpInternal.RateSegment[] storage segments,
        uint256 amount,
        uint256 fixedRate_,
        uint64 endTime,
        uint8 durationMonths,
        bool rollover
    ) internal {
        if (amount == 0) return;
        segments.push();
        CdpInternal.RateSegment storage tail = segments[segments.length - 1];
        tail.amount = amount;
        // For fixed segments the `rate` field carries the locked rate so
        // accrual (which reads `seg.rate` for fixed segments too) uses
        // the multiplier-derived rate, matching Rust:856-879 semantics.
        tail.rate = fixedRate_;
        tail.fixedRate = CdpFixedRate.FixedRate({
            rate: fixedRate_,
            end: CdpFixedRate.FixedRateEnd({
                endTime: endTime,
                rollover: rollover,
                durationMonths: durationMonths
            })
        });
    }

    /// @notice Post-op invariant: the per-bucket fixed amounts on
    ///         `fixedRateCaps` must equal the sum of fixed amounts in
    ///         the touched position (PLUS whatever other positions
    ///         already contributed). We measure the per-position
    ///         contribution and assert it never exceeds the bucket
    ///         counter (necessary condition; the sum equality is a
    ///         consequence of monotonic application via
    ///         `applyDeltaToCaps`).
    function _assertFixedRateLedgerAlignment(StoredPosition storage p) internal view {
        (uint256 p1, uint256 p3, uint256 p6) = _sumPositionFixed(p);
        if (p1 > fixedRateCaps.oneMonth.amount) revert FixedRateLedgerMismatch();
        if (p3 > fixedRateCaps.threeMonth.amount) revert FixedRateLedgerMismatch();
        if (p6 > fixedRateCaps.sixMonth.amount) revert FixedRateLedgerMismatch();
    }

    /// @notice REMEDIATION (H3): decrement the global `fixedRateCaps` buckets by
    ///         the fixed amount a debt reduction just removed from a position.
    ///         Pass the position's per-duration fixed totals captured BEFORE the
    ///         drain (and AFTER any accrual-driven expiry, which already adjusts
    ///         the caps itself); this recomputes the totals now and applies the
    ///         shrinkage. Without this the caps only ever ratcheted up on early
    ///         repay/close/liquidation — fixed segments were popped from the
    ///         position but the buckets never shrank — so phantom fixed debt
    ///         accumulated until `fixedRateAggregateCapHolds` permanently blocked
    ///         all fixed/peg-debt borrows (a self-worsening feature DoS).
    function _releaseFixedCaps(uint256 before1, uint256 before3, uint256 before6, StoredPosition storage p)
        internal
    {
        (uint256 a1, uint256 a3, uint256 a6) = _sumPositionFixed(p);
        CdpFixedRate.SegmentDeltas memory d;
        if (before1 > a1) d.oneMonth = CdpFixedRate.SegmentDelta({amount: before1 - a1, isNegative: true});
        if (before3 > a3) d.threeMonth = CdpFixedRate.SegmentDelta({amount: before3 - a3, isNegative: true});
        if (before6 > a6) d.sixMonth = CdpFixedRate.SegmentDelta({amount: before6 - a6, isNegative: true});
        CdpFixedRate.applyDeltaToCaps(fixedRateCaps, d);
    }

    function _sumPositionFixed(StoredPosition storage p)
        internal
        view
        returns (uint256 oneM, uint256 threeM, uint256 sixM)
    {
        for (uint256 i = 0; i < p.rate_segments.length; ++i) {
            CdpInternal.RateSegment storage s = p.rate_segments[i];
            if (s.fixedRate.end.endTime == 0) continue;
            uint8 d = s.fixedRate.end.durationMonths;
            if (d == 1) oneM += s.amount;
            else if (d == 3) threeM += s.amount;
            else if (d == 6) sixM += s.amount;
        }
        for (uint256 i = 0; i < p.peg_rate_segments.length; ++i) {
            CdpInternal.RateSegment storage s = p.peg_rate_segments[i];
            if (s.fixedRate.end.endTime == 0) continue;
            uint8 d = s.fixedRate.end.durationMonths;
            if (d == 1) oneM += s.amount;
            else if (d == 3) threeM += s.amount;
            else if (d == 6) sixM += s.amount;
        }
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
    function repay(uint256 positionId, address positionOwner, uint256 amount, bytes32 borrowAsset)
        external
        nonReentrant
        notFrozen
    {
        if (amount == 0) revert ZeroAmount();
        StoredPosition storage p = _positions[positionId];
        if (!p.exists || p.owner != positionOwner) revert PositionNotFound(positionId);

        // [STEP 1: accrue then snapshot]
        _accruePosition(p);
        uint256 currentDebt = CdpInternal.totalPositionDebt(_loadMemPosition(p));
        // H3: snapshot the position's per-duration fixed totals AFTER accrual
        // (which already released caps for any naturally-expired segments) so we
        // can release the caps for whatever this repay pops early.
        (uint256 fx1, uint256 fx3, uint256 fx6) = _sumPositionFixed(p);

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
        _releaseFixedCaps(fx1, fx3, fx6, p);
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
        _retireDebt(principalPaid);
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

        emit Repaid(positionOwner, positionId, effectiveAmount);

        // [STEP 6: Invariant B — post-op per-position solvency.]
        _assertPositionSolventPostOp(p);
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

        // [STEP 4: stage the propagation, call engine]
        // Min-2 (FIXED): forward the real liquidator (`msg.sender`) to the
        // engine via the 3-arg `liquidate`, so the keeper/caller fee routes to
        // the actual liquidator and not to this CDP (which the engine would
        // otherwise see as `msg.sender`). Also mirrored into `repayPropagation`.
        repayPropagation = LiquidationPropagation({
            targetOwner: positionOwner,
            targetPositionId: positionId,
            caller: msg.sender,
            totalRepaid: 0,
            active: true
        });

        // Timer-only lane flag — must survive to STEP 6, where the post-op
        // solvency assert is skipped: an in-band position is DELIBERATELY left
        // above maxLtv under the delay timer's protection.
        bool timerOnlyLane = false;
        if (address(liquidationEngine) != address(0)) {
            // Reset the venue-recall accumulator before the engine runs Step 1.5
            // (which calls back into `applyVenueRecall`).
            _recalledDebtThisLiq = 0;
            liquidationEngine.liquidate(positionId, positionOwner, msg.sender);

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
        repayPropagation.active = false;

        _assertCollateralRateAlignment();

        // [STEP 6: Invariant B — post-op per-position solvency.] Skip when
        //         the position was wiped by the cascade (B-1 fix sets
        //         `exists = false` on full liquidation), AND skip for a FROZEN
        //         position: it is intentionally left with residual debt backed by
        //         the (not-yet-liquidatable) frozen USDC pending the blacklist
        //         auction, so a real-price solvency assertion would wrongly revert.
        //         ALSO skip on the timer-only lane: an in-band position sits
        //         above maxLtv by design while the delay timer runs — asserting
        //         solvency would revert the very call that armed the timer.
        if (p.exists && !frozen && !timerOnlyLane) {
            _assertPositionSolventPostOp(p);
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
        // H3: snapshot fixed totals before the wipe so the caps are released.
        (uint256 fx1, uint256 fx3, uint256 fx6) = _sumPositionFixed(p);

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
        _releaseFixedCaps(fx1, fx3, fx6, p); // H3: buckets now empty for this position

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
        (uint256 fx1, uint256 fx3, uint256 fx6) = _sumPositionFixed(p);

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

        // H3: release the fixed caps for segments this partial liquidation popped.
        _releaseFixedCaps(fx1, fx3, fx6, p);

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
        uint256 totalDebt = CdpInternal.totalPositionDebt(_loadMemPosition(p));
        uint256 closeAmount = MembraneMath.mulRatio(clamped, totalDebt, MembraneConstants.DECIMAL_FRACTIONAL);
        // H3: snapshot fixed totals after accrual, before the drain.
        (uint256 fx1, uint256 fx3, uint256 fx6) = _sumPositionFixed(p);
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

        // H3: release the fixed caps for segments this close popped early.
        _releaseFixedCaps(fx1, fx3, fx6, p);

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
                    if (isCustodiedDenom[entry.asset_denom] && custodyClone != address(0)) {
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

        // [STEP 7: Invariant B — post-op per-position solvency.] Skip on a
        //         100% close — the position has no residual debt and we'd
        //         just be doing a trivial-zero check.
        if (clamped != MembraneConstants.DECIMAL_FRACTIONAL) {
            _assertPositionSolventPostOp(p);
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
        for (uint256 i = 0; i < positionIds.length; ++i) {
            StoredPosition storage p = _positions[positionIds[i]];
            if (!p.exists || p.owner != positionOwner) revert PositionNotFound(positionIds[i]);
            _accruePosition(p);
            // Invariant B — every position whose state we just touched
            // must remain solvent under live oracle reads.
            _assertPositionSolventPostOp(p);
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
                list[i].timeAffiliated = uint64(block.timestamp);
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
        pendingBadDebt += amount;
        uint256 head = pendingBadDebt;
        pendingBadDebt = 0;
        _absorbBadDebt(asset, head);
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
    // positions. Global bans + the 150k/500k gas budgets together cap
    // griefing at one wasted liquidation per ban-window per venue.
    // -----------------------------------------------------------------

    /// @notice Register a deployment-vault pointer against a position.
    /// @dev    REMEDIATION (Stream 4 / DV-1, DV-2, DV-4):
    ///         - Only the position owner may add pointers.
    ///         - Position is capped at `MAX_DEPLOYMENT_VENUES_PER_POSITION`.
    ///         - Globally-banned venues are rejected with `VenueGloballyBanned`.
    ///         - Duplicate pointers within the same position are rejected.
    ///         - We IMMEDIATELY probe `IDeployableVenue.retrievableCdt(msg.sender)`
    ///           and reject when zero / reverts (`VenueHasNoFunds`). This
    ///           prevents users from bloating `deployedTo[]` with empty
    ///           or unimplemented contract addresses, which would force the
    ///           LE to burn gas on dead pointers during liquidation.
    /// @param  positionId      target position.
    /// @param  venue           contract implementing `IDeployableVenue`.
    /// @param  deployedAmount  informational; the protocol never trusts
    ///                         this number for accounting — balance-delta
    ///                         is the canonical signal.
    function registerDeploymentVenue(uint256 positionId, address venue, uint256 deployedAmount)
        external
        nonReentrant
    {
        if (venue == address(0)) revert ZeroAddress();
        StoredPosition storage p = _positions[positionId];
        if (!p.exists) revert PositionNotFound(positionId);
        if (p.owner != msg.sender) revert NotPositionOwner();

        // [STEP 1: per-position cap]
        if (p.deployedTo.length >= MAX_DEPLOYMENT_VENUES_PER_POSITION) {
            revert TooManyDeploymentVenues(MAX_DEPLOYMENT_VENUES_PER_POSITION);
        }
        // [/STEP 1]

        // [STEP 2: global-ban gate]
        uint64 bannedUntil = globalVenueBannedUntil[venue];
        if (bannedUntil > block.timestamp) {
            revert VenueGloballyBanned(venue, bannedUntil);
        }
        // [/STEP 2]

        // [STEP 3: duplicate check]
        uint256 n = p.deployedTo.length;
        for (uint256 i = 0; i < n; ++i) {
            if (p.deployedTo[i].venue == venue) revert VenueAlreadyRegistered(venue);
        }
        // [/STEP 3]

        // [STEP 4: immediate-probe — confirm the venue has funds for THIS
        //          user right now. Wrapped in try/catch so an EOA / non-
        //          conformant contract is rejected with the typed error
        //          rather than bubbling an opaque revert.]
        try IDeployableVenue(venue).retrievableCdt(msg.sender) returns (uint256 retrievable) {
            if (retrievable == 0) revert VenueHasNoFunds(venue);
        } catch {
            revert VenueHasNoFunds(venue);
        }
        // [/STEP 4]

        p.deployedTo.push(DeploymentVenue({venue: venue, deployedAmount: deployedAmount}));
        emit DeploymentVenueRegistered(positionId, venue, deployedAmount);
    }

    /// @notice Remove a deployment-vault pointer from a position.
    /// @dev    REMEDIATION (Stream 4 / DV-1): swap-and-pop O(1) removal.
    ///         Only the position owner may deregister. Reverts with
    ///         `VenueNotRegistered` if the venue is absent.
    function deregisterDeploymentVenue(uint256 positionId, address venue)
        external
        nonReentrant
    {
        StoredPosition storage p = _positions[positionId];
        if (!p.exists) revert PositionNotFound(positionId);
        if (p.owner != msg.sender) revert NotPositionOwner();

        uint256 n = p.deployedTo.length;
        for (uint256 i = 0; i < n; ++i) {
            if (p.deployedTo[i].venue == venue) {
                if (i != n - 1) {
                    p.deployedTo[i] = p.deployedTo[n - 1];
                }
                p.deployedTo.pop();
                emit DeploymentVenueDeregistered(positionId, venue);
                return;
            }
        }
        revert VenueNotRegistered(venue);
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
        // H3: snapshot fixed totals before the drain (caller `liquidate` accrued).
        (uint256 fx1, uint256 fx3, uint256 fx6) = _sumPositionFixed(p);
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
        // H3: release the fixed caps for segments this recall popped early.
        _releaseFixedCaps(fx1, fx3, fx6, p);
        // [/STEP 3]

        // [STEP 4: informational venue-side bookkeeping]
        uint256 n = p.deployedTo.length;
        for (uint256 i = 0; i < n; ++i) {
            if (p.deployedTo[i].venue == venue) {
                p.deployedTo[i].deployedAmount = recalledAmount >= p.deployedTo[i].deployedAmount
                    ? 0
                    : p.deployedTo[i].deployedAmount - recalledAmount;
                break;
            }
        }
        // [/STEP 4]

        // [STEP 5: burn the recalled CDT to keep `creditMinted` in lockstep
        //          with the live token supply. WHY HERE: the LE forwarded
        //          the recalled CDT to this contract via `safeTransfer`
        //          BEFORE calling `applyVenueRecall`, so the tokens sit on
        //          our balance. Burning them retires the debt physically.
        //          Idempotent guards: if the LE failed to forward (mis-
        //          configured BURNER_ROLE, etc.), the burn would revert and
        //          the LE-side measurement would still over-report. The
        //          burn is therefore inside a try/catch so accounting still
        //          settles even if the physical burn is degraded — admins
        //          can sweep any residue post-cascade.]
        if (address(debtContract) != address(0)) {
            IERC20 cdt = IERC20(address(debtContract.cdt()));
            if (address(cdt) != address(0)) {
                uint256 selfBalance = cdt.balanceOf(address(this));
                uint256 burnAmt = toDrain > selfBalance ? selfBalance : toDrain;
                if (burnAmt > 0) {
                    try IMintableBurnableERC20(address(cdt)).burn(address(this), burnAmt) {}
                    catch { /* admin sweep on degraded burn */ }
                }
            }
        }
        // [/STEP 5]

        emit VenueRecallSucceeded(positionId, venue, toDrain);
    }

    /// @notice Engine-only: mark a venue's liquidation attempt as failed.
    ///         Removes the venue from the position and GLOBAL-bans it for
    ///         `VENUE_BAN_DURATION` (1 day).
    /// @dev    REMEDIATION (Stream 4 / DV-2, DV-5):
    ///         - Called by the LE when `retrievableCdt` reverts /
    ///           out-of-gases, when `repayUserDebt` reverts, or when the
    ///           balance-delta after `repayUserDebt` is zero.
    ///         - Swap-and-pop deletion from the position-level list.
    ///         - Sets `globalVenueBannedUntil[venue] = now + 1 day`.
    ///         - Subsequent liquidations skip the venue entirely; new
    ///           registrations reject it.
    function markVenueLiquidationFailed(uint256 positionId, address venue)
        external
        onlyEngine
    {
        StoredPosition storage p = _positions[positionId];
        // Defensive: position may have been closed mid-cascade; the ban
        // still applies globally.
        if (p.exists) {
            uint256 n = p.deployedTo.length;
            for (uint256 i = 0; i < n; ++i) {
                if (p.deployedTo[i].venue == venue) {
                    if (i != n - 1) {
                        p.deployedTo[i] = p.deployedTo[n - 1];
                    }
                    p.deployedTo.pop();
                    break;
                }
            }
        }

        uint64 bannedUntil = uint64(block.timestamp + VENUE_BAN_DURATION);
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
            if (isCustodiedDenom[d] && _isFrozenFor(positionId, d)) return true;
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
            // VALUATION REQUIRES A LIVE ORACLE. `_resolvePricesView` is
            // revert-safe and yields all-zero prices when the oracle is unset,
            // which would read as "worth $0" and DEMOTE every isolated
            // position on its next action. Custody must never move because a
            // price feed is missing, so bail out and leave custody as-is.
            if (address(oracle) == address(0)) return;
            uint256[] memory prices = _resolvePricesView(p);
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
            address cloneAddr = _mintOrRecycleClone(positionId);
            custodyOf[positionId] = cloneAddr;
            emit UsdcCustodyDeployed(positionId, cloneAddr);
            IPositionCustody c = IPositionCustody(cloneAddr);
            uint256 n = p.collateral_assets.length;
            for (uint256 i = 0; i < n; ++i) {
                bytes32 d = p.collateral_assets[i].asset_denom;
                if (!isCustodiedDenom[d]) continue;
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
        address holder = isCustodiedDenom[denom] ? custodyOf[positionId] : address(this);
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

        if (isCustodiedDenom[denom]) {
            address clone = custodyOf[positionId];
            if (clone == address(0)) revert NoProbeHolder(positionId, denom);
            frozen = IPositionCustody(clone).probeSelfFrozen(address(token));
        } else {
            // Pooled denom: the holder IS this contract, so the probe runs
            // inline. Owner ruling 2026-08-27 — below CUSTODY_VALUE_FLOOR the
            // collateral never left the shared pool; those positions are the
            // spam-tier minimum and may be frozen and auctioned like any other.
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

    /// @notice The first denom in `p`'s collateral list that is custodied, or
    ///         `bytes32(0)` when it holds none.
    function _custodiedDenomIn(StoredPosition storage p) internal view returns (bytes32) {
        uint256 n = p.collateral_assets.length;
        for (uint256 i = 0; i < n; ++i) {
            bytes32 d = p.collateral_assets[i].asset_denom;
            if (isCustodiedDenom[d]) return d;
        }
        return bytes32(0);
    }

    /// @notice Auction quote: the clone, the CDT-denominated face value of the
    ///         auction lot, and the owner (default `sendExcessTo`).
    /// @dev    THE LOT IS THE WHOLE CLONE: settlement detaches the clone with
    ///         everything in it (see {extractFrozenCollateral}), so the quote
    ///         prices EVERY custodied entry the position still holds — frozen
    ///         or not — at oracle value, NOT just the frozen one. Each entry
    ///         is capped at the clone's LIVE balance, so a balance the issuer
    ///         destroyed outright (Tether `destroyBlackFunds`) quotes 0 and a
    ///         fully-destroyed lot fails auction start with `NothingToAuction`.
    ///         Oracle-valuing the lot also fixes the former raw-unit quote,
    ///         which mispriced any non-18-decimal or non-$1 custodied denom.
    function quoteFrozenAuction(uint256 positionId)
        external
        view
        returns (address clone, uint256 faceValue, address positionOwner)
    {
        StoredPosition storage p = _positions[positionId];
        clone = custodyOf[positionId];
        positionOwner = p.owner;
        if (clone == address(0)) return (clone, 0, positionOwner);
        uint256[] memory prices = _resolvePricesView(p);
        uint256 n = p.collateral_assets.length;
        for (uint256 i = 0; i < n && i < prices.length; ++i) {
            CdpInternal.CAsset storage c = p.collateral_assets[i];
            if (!isCustodiedDenom[c.asset_denom]) continue;
            uint256 amt = c.asset_amount;
            uint256 live = IPositionCustody(clone).balance(address(assetToken[c.asset_denom]));
            if (live < amt) amt = live;
            if (amt == 0) continue;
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

    /// @notice Remove EVERY custodied `CAsset` from a position and reverse its
    ///         active-collateral accounting (rate-assurance + supply cap).
    ///         Returns the total amount removed. Idempotent (0 if absent).
    /// @dev    With exactly one custodied denom this is bit-identical to the
    ///         old single-`usdcDenom` removal.
    function _removeUsdcCollateral(StoredPosition storage p) internal returns (uint256 usdcAmount) {
        uint256 n = custodiedDenoms.length;
        for (uint256 i = 0; i < n; ++i) {
            usdcAmount += _removeCustodiedCollateral(p, custodiedDenoms[i]);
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
        if (distribute && address(revenueDistributor) != address(0)) {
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
            debtContract.settleRevenue(interestPaid);
        }
        // [/STEP CIR-3]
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
        Tokenfactory.send(cdt, address(revenueDistributor), amount);
        _attributeRevenueByCollateral(p, amount);
    }

    /// @notice Split `amount` of collected interest revenue across the
    ///         position's collateral assets by COLLATERAL VALUE WEIGHT and
    ///         record each slice at the RevenueDistributor.
    /// @dev    Weight math is identical to `_positionEffectiveRateView` —
    ///         `weight_i = assetValue_i * 1e18 / collateralValue` — which is
    ///         also how Rust attributes accrued interest per collateral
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
    ///         every custodied entry is removed from the position and its
    ///         clone is detached to `winner`, who claims directly from the
    ///         clone once the issuer un-freezes it. LEGACY `extractFrozenUsdc`
    ///         generalized to any custodied denom.
    /// @dev    `onlyAuction`. The position may be left insolvent (residual debt
    ///         after collateral removal) — that is intentional; a subsequent
    ///         conclude/route path handles it. No solvency assertion here.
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
            // H3: snapshot fixed totals before the drain (accrued at STEP above).
            (uint256 fx1, uint256 fx3, uint256 fx6) = _sumPositionFixed(p);
            uint256 principalRepaid = _drainPositionDebt(p, repaid);
            _reduceDebtLedgers(p.borrowAsset, principalRepaid);
            _releaseFixedCaps(fx1, fx3, fx6, p); // H3
        }

        // Remove every custodied entry from the position so it is never
        // double-counted, then hand the frozen clone to the auction winner.
        uint256 faceAmount = _removeUsdcCollateral(p);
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
    /// @dev    Non-frozen collateral (mixed insolvent case from `liquidate`) is
    ///         written off here; its seizure/sale is the LiquidationEngine's
    ///         (currently unwired) responsibility — the same limitation the
    ///         port's `_closePositionFully` already carries.
    function _routeFrozenToBadDebtInternal(StoredPosition storage p, uint256 positionId, address clone) internal {
        uint256 badDebt = CdpInternal.totalPositionDebt(_loadMemPosition(p));
        bytes32 borrowAssetCached = p.borrowAsset;

        // Route the debt into the existing bad-debt cascade, keyed on the
        // frozen custodied collateral. The sole caller guarantees every
        // remaining entry is custodied+frozen. With several frozen denoms the
        // debt is split EQUALLY (remainder to the first): the split only
        // drives per-denom slash attribution, and an equal split keeps this
        // last-resort path free of any oracle dependence that could revert it.
        if (badDebt > 0 && address(ltvDisco) != address(0)) {
            uint256 entries = p.collateral_assets.length;
            if (entries <= 1) {
                ltvDisco.queueAuction(_custodiedDenomIn(p), badDebt);
            } else {
                uint256 share = badDebt / entries;
                uint256 first = badDebt - share * (entries - 1);
                for (uint256 i = 0; i < entries; ++i) {
                    uint256 amt = i == 0 ? first : share;
                    if (amt > 0) ltvDisco.queueAuction(p.collateral_assets[i].asset_denom, amt);
                }
            }
        }

        // Clear debt + reverse the system ledgers (now owned by the cascade).
        // H1: the ledgers track principal only — reverse the principal portion
        // of the written-off debt (badDebt minus its accrued-interest part).
        uint256 principalWritten = badDebt > p.pending_interest ? badDebt - p.pending_interest : 0;
        // H3: snapshot fixed totals before the wipe so the caps are released.
        (uint256 fx1, uint256 fx3, uint256 fx6) = _sumPositionFixed(p);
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
        _releaseFixedCaps(fx1, fx3, fx6, p); // H3

        // Reverse ALL collateral accounting (frozen + any non-frozen).
        uint256 faceAmount;
        uint256 n = p.collateral_assets.length;
        for (uint256 i = 0; i < n; ++i) {
            CdpInternal.CAsset storage c = p.collateral_assets[i];
            uint256 amt = c.asset_amount;
            if (amt == 0) continue;
            if (isCustodiedDenom[c.asset_denom]) faceAmount += amt;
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
    ///         the credit price, and the CDT recallable from deployment venues.
    ///         Engine step 1 (`_step1_debtAccrue`). `onlyEngine`.
    function accrueAndReadDebt(uint256 positionId, address positionOwner)
        external
        onlyEngine
        returns (uint256 totalDebt, uint256 creditPrice, uint256 venueRecallAmount)
    {
        StoredPosition storage p = _positions[positionId];
        if (!p.exists || p.owner != positionOwner) revert PositionNotFound(positionId);
        _accruePosition(p);
        totalDebt = CdpInternal.totalPositionDebt(_loadMemPosition(p));
        creditPrice = _creditPriceForController();
        venueRecallAmount = _retrievableVenueCdt(p, totalDebt);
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
        venueRecallAmount = _retrievableVenueCdt(p, totalDebt);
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
        if (isCustodiedDenom[asset]) {
            address clone = custodyOf[positionId];
            if (clone == address(0)) return false;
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
            if (isCustodiedDenom[denoms[i]]) {
                // Pull custodied collateral out of the position's clone first.
                address clone = custodyOf[positionId];
                if (clone == address(0)) continue;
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
    ///         at `cap`. Gas-metered, revert-safe per venue.
    function _retrievableVenueCdt(StoredPosition storage p, uint256 cap) internal view returns (uint256 total) {
        uint256 vn = p.deployedTo.length;
        for (uint256 i = 0; i < vn; ++i) {
            address venue = p.deployedTo[i].venue;
            if (venue == address(0)) continue;
            try IDeployableVenue(venue).retrievableCdt{gas: VENUE_VIEW_GAS_LIMIT}(p.owner) returns (uint256 r) {
                total += r;
            } catch {}
            if (total >= cap) return cap;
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

    /// @notice Stream 3 fixed-rate port — typed snapshot of `fixedRateCaps`.
    ///         The auto-generated public getter returns a flat tuple; this
    ///         convenience wrapper returns the struct so tests can read
    ///         per-bucket amounts directly.
    function fixedRateCapsView() external view returns (CdpFixedRate.FixedRateCaps memory) {
        return fixedRateCaps;
    }

    /// @notice Stream 3 fixed-rate port — number of peg-pool segments on
    ///         a position. Useful for tests that want to verify the peg
    ///         path populated `peg_rate_segments`.
    function pegRateSegmentsLength(uint256 positionId) external view returns (uint256) {
        return _positions[positionId].peg_rate_segments.length;
    }

    /// @notice Stream 3 fixed-rate port — per-position peg segment view.
    ///         Returns `(amount, rate, endTime, durationMonths, rollover)`
    ///         for the segment at `idx`.
    function pegRateSegmentAt(uint256 positionId, uint256 idx)
        external
        view
        returns (uint256 amount, uint256 rate, uint64 endTime, uint8 durationMonths, bool rollover)
    {
        CdpInternal.RateSegment storage seg = _positions[positionId].peg_rate_segments[idx];
        return (seg.amount, seg.rate, seg.fixedRate.end.endTime, seg.fixedRate.end.durationMonths, seg.fixedRate.end.rollover);
    }

    /// @notice Stream 3 fixed-rate port — regular segment view. Returns
    ///         the same shape as `pegRateSegmentAt`.
    function rateSegmentAt(uint256 positionId, uint256 idx)
        external
        view
        returns (uint256 amount, uint256 rate, uint64 endTime, uint8 durationMonths, bool rollover)
    {
        CdpInternal.RateSegment storage seg = _positions[positionId].rate_segments[idx];
        return (seg.amount, seg.rate, seg.fixedRate.end.endTime, seg.fixedRate.end.durationMonths, seg.fixedRate.end.rollover);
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
            if (collWired) {
                try coll.currentMaxLTV(sc.asset_denom) returns (uint256 v) {
                    ltv = v;
                } catch {
                    ltv = 0;
                }
            }
            b.collateral_types[i] = CdpInvariants.CollateralType({denom: sc.asset_denom, max_LTV: ltv});
            b.collateral_supply_caps[i] =
                CdpInvariants.SupplyCap({denom: sc.asset_denom, current: sc.current, cap: sc.cap});
        }
        // [/STEP 1]

        // [STEP 2: assemble config snapshot]
        CdpInvariants.Config memory c;
        c.owner = owner;
        c.governance = governance;
        c.liq_fee = liqFee;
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
    /// @dev    Cost: O(numCollateralAssets) per call. Positions typically
    ///         have 1-3 collateral types; not a performance concern.
    function _assertPositionSolventPostOp(StoredPosition storage p) internal view {
        // [STEP 1] Sum the post-state debt from the in-storage segments.
        uint256 debtCdt = p.pending_interest;
        for (uint256 i = 0; i < p.rate_segments.length; ++i) {
            debtCdt += p.rate_segments[i].amount;
        }
        for (uint256 i = 0; i < p.peg_rate_segments.length; ++i) {
            debtCdt += p.peg_rate_segments[i].amount;
        }
        if (debtCdt == 0) return; // no debt → trivially solvent

        // [STEP 2] Convert debt to USD via the live credit-price reader.
        // The reader has a 3-tier fallback (oracle → snapshot → peg) so it
        // cannot DoS; worst case it returns the peg (1e18) and the check
        // proceeds against a 1:1 valuation.
        uint256 creditPrice = _creditPriceForController();
        uint256 debtValueUSD = MembraneMath.mulRatio(
            debtCdt, creditPrice, MembraneConstants.DECIMAL_FRACTIONAL
        );

        // [STEP 3] Re-derive the collateral-backed USD from scratch using
        // LIVE oracle + LIVE currentMaxLTV reads. Deliberately INDEPENDENT
        // of any cached `max_borrow_LTV` on the position so cap-formula
        // bugs in `increaseDebt` cannot mask under-collateralization.
        uint256 collateralBackedUSD = 0;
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

        if (debtValueUSD > collateralBackedUSD) {
            revert PositionUnsolventPostOp(p.position_id, debtValueUSD, collateralBackedUSD);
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

    function _refreshLtvFromCollateral(StoredPosition storage p) internal {
        if (address(collateral) == address(0)) return;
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
    ///             max share of the basket TOTAL `current` for this asset.
    ///         (b) `cap > DECIMAL_FRACTIONAL` (absolute): the cap is an
    ///             absolute token amount.
    ///         Mode (a) mirrors Rust `risk_engine.rs:154-207` exactly;
    ///         mode (b) preserves the registerSupplyCap(1_000_000e18)
    ///         pattern used in the existing test rig.
    function _enforceSupplyCap(SupplyCap storage sc) internal view {
        if (sc.cap == 0) return;
        if (sc.cap > MembraneConstants.DECIMAL_FRACTIONAL) {
            // Absolute cap.
            if (sc.current > sc.cap) revert SupplyCapExceeded(sc.asset_denom, sc.current, sc.cap);
            return;
        }
        // Ratio cap — current / basketTotal <= sc.cap. We approximate
        // basketTotal as the sum of every supplyCap[].current. Cheap to
        // iterate because `supplyCaps.length` is governance-bounded.
        uint256 total = 0;
        for (uint256 i = 0; i < supplyCaps.length; ++i) {
            total += supplyCaps[i].current;
        }
        if (total == 0) return; // bootstrap
        uint256 ratio = MembraneMath.mulRatio(sc.current, MembraneConstants.DECIMAL_FRACTIONAL, total);
        if (ratio > sc.cap) revert SupplyCapExceeded(sc.asset_denom, ratio, sc.cap);
    }

    // -----------------------------------------------------------------
    // Rate engine — Class D port of rates.rs
    // -----------------------------------------------------------------

    /// @notice Run the per-position accrual loop, mirroring Rust `accrue`
    ///         (rates.rs:949-1338) at structural fidelity.
    ///
    /// @dev    PORT (REMEDIATION Major-C-1):
    ///         1. elapsed = now - p.lastAccrued.
    ///         2. For each rate segment, compute interest = amount * rate
    ///            * elapsed / 1e18 / SECONDS_PER_YEAR.
    ///         3. Sum to gross.
    ///         4. Apply SystemDiscounts via `applyDiscount`.
    ///         5. Add discounted interest to `pending_interest` and
    ///            `total_interest_accrued`.
    ///         6. Update p.lastAccrued.
    ///
    ///         Live per-asset destination rates are computed in
    ///         `_refreshAdaptiveRate(denom)` (called from
    ///         `_positionEffectiveRate` before each segment-append).
    ///         Per-asset pending_revenue routing is owned by the
    ///         RevenueDistributor (Phase C), not the rate engine.
    function _accruePosition(StoredPosition storage p) internal {
        if (p.rate_segments.length == 0 && p.peg_rate_segments.length == 0) {
            p.lastAccrued = uint64(block.timestamp);
            return;
        }
        uint64 prev = p.lastAccrued == 0 ? uint64(block.timestamp) : p.lastAccrued;
        uint256 elapsed = block.timestamp - uint256(prev);
        if (elapsed == 0) return;

        // [STEP 1: sum per-segment interest across both pools and HANDLE
        //          FIXED-RATE EXPIRATION (rates.rs:910-945). Regular pool
        //          first, then peg pool — rates.rs:1186-1224 treats them
        //          symmetrically.]
        uint256 gross = 0;
        uint64 nowTs = uint64(block.timestamp);
        // Acquisition bump retired (HP-22): both pools share one collateral-
        // weighted rate (used for fixed-rate rollover recalcs and
        // fixed->variable conversions).
        uint256 weightedRate = _positionEffectiveRateView(p);

        gross += _accrueAndExpireSegments(p.rate_segments, elapsed, weightedRate, nowTs);
        gross += _accrueAndExpireSegments(p.peg_rate_segments, elapsed, weightedRate, nowTs);
        // [/STEP 1]

        // [STEP 2: apply SystemDiscounts]
        uint256 discount = address(systemDiscounts) != address(0)
            ? systemDiscounts.getDiscountFor(p.owner)
            : 0;
        uint256 discounted = CdpInternal.applyDiscount(gross, discount);
        // [/STEP 2]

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

    /// @notice Accrue interest on one pool's segments and, in the same
    ///         pass, run `CdpFixedRate.checkAndHandleFixedRateExpiration`
    ///         so expired fixed segments either roll over (rate refresh +
    ///         endTime extension) or flip to variable. On a fixed→variable
    ///         conversion we shift the bucket counter on `fixedRateCaps`
    ///         via `applyDeltaToCaps`.
    /// @custom:cite rates.rs:1186-1224, rates.rs:910-945.
    function _accrueAndExpireSegments(
        CdpInternal.RateSegment[] storage segments,
        uint256 elapsed,
        uint256 collateralWeightedRate,
        uint64 nowTs
    ) internal returns (uint256 grossInterest) {
        for (uint256 i = 0; i < segments.length; ++i) {
            CdpInternal.RateSegment storage seg = segments[i];
            if (seg.amount == 0 || seg.rate == 0) {
                // Still check expiration in case of zero-amount-rolled segments.
            } else {
                grossInterest += CdpInternal.segmentInterest(seg.amount, seg.rate, elapsed);
            }

            if (seg.fixedRate.end.endTime == 0) continue;

            CdpFixedRate.ExpirationOutcome memory outcome =
                CdpFixedRate.checkAndHandleFixedRateExpiration(
                    seg.fixedRate, fixedRateCaps, collateralWeightedRate, nowTs
                );

            if (outcome.rolledOver) {
                // Rate + endTime were recomputed. Persist them; amount and
                // bucket assignment remain unchanged.
                seg.fixedRate = outcome.newFixedRate;
                seg.rate = outcome.newFixedRate.rate;
            } else if (outcome.convertedToVariable) {
                // Flip to variable: zero out fixed metadata. Bucket
                // counter must reflect the conversion: amount moves OUT
                // of the matched duration bucket. Rust:debt_manager.rs:104-112
                // tracks this in `SegmentDeltas` and apply_delta_to_caps
                // decrements the bucket.
                CdpFixedRate.SegmentDeltas memory d;
                CdpFixedRate.SegmentDelta memory neg =
                    CdpFixedRate.SegmentDelta({amount: seg.amount, isNegative: true});
                if (outcome.durationBefore == 1) d.oneMonth = neg;
                else if (outcome.durationBefore == 3) d.threeMonth = neg;
                else if (outcome.durationBefore == 6) d.sixMonth = neg;
                CdpFixedRate.applyDeltaToCaps(fixedRateCaps, d);

                seg.fixedRate = CdpFixedRate.emptyFixedRate();
                // Variable rate after flip: snapshot the current variable
                // rate so subsequent accrual integrates correctly. We
                // cannot leave `seg.rate` at the prior fixed rate or the
                // segment would keep paying the fixed rate forever.
                seg.rate = collateralWeightedRate;
            }
        }
    }

    /// @notice View-mode variant of `_positionEffectiveRate` used inside
    ///         `_accruePosition` to avoid the mutating `_refreshAdaptiveRate`
    ///         call (which would itself try to re-enter the rate refresh
    ///         loop while we're mid-accrual). Reads the stored adaptive
    ///         rates and composes the weighted-average locally.
    function _positionEffectiveRateView(StoredPosition storage p)
        internal
        view
        returns (uint256 rate)
    {
        uint256[] memory prices = _resolvePricesView(p);
        uint256 cv = CdpInternal.collateralValue(_loadMemPosition(p), prices);
        uint256 weightedRate = ratesConfig.baseInterestRate;
        if (cv > 0) {
            uint256 accumRate = 0;
            for (uint256 i = 0; i < p.collateral_assets.length; ++i) {
                CdpInternal.CAsset storage entry = p.collateral_assets[i];
                uint256 px = i < prices.length ? prices[i] : 0;
                uint256 assetV = MembraneMath.mulRatio(
                    px, entry.asset_amount, MembraneConstants.DECIMAL_FRACTIONAL
                );
                uint256 weight = MembraneMath.mulRatio(assetV, MembraneConstants.DECIMAL_FRACTIONAL, cv);
                uint256 storedAdaptive = currentAdaptiveRate[entry.asset_denom];
                if (storedAdaptive == 0) storedAdaptive = ratesConfig.baseInterestRate;
                accumRate += MembraneMath.mulRatio(
                    storedAdaptive, weight, MembraneConstants.DECIMAL_FRACTIONAL
                );
            }
            if (accumRate > 0) weightedRate = accumRate;
        }
        rate = CdpInternal.computeBorrowRate(weightedRate, ratesConfig);
    }

    /// @notice Compute the per-position effective borrow rate for the
    ///         NEXT rate segment.
    /// @dev    ACQUISITION BUMP RETIRED (W1 Stage 3 — HP-22): peg and
    ///         regular debt now quote the same value-weighted adaptive
    ///         rate read from `currentAdaptiveRate[denom]` snapshots (the
    ///         `includeBump` / per-asset `weightedInvLtv` plumbing was
    ///         deleted).
    function _positionEffectiveRate(StoredPosition storage p)
        internal
        returns (uint256 rate)
    {
        // [STEP 1: refresh per-asset adaptive rate snapshots LIVE before we
        //          read them (avoidance-rate destination + smoothing).]
        for (uint256 i = 0; i < p.collateral_assets.length; ++i) {
            _refreshAdaptiveRate(p.collateral_assets[i].asset_denom);
        }
        // [/STEP 1]

        // [STEP 2: value-weighted adaptive rate.
        //          Weights = each asset's value share of total collateral.]
        uint256[] memory prices = _resolvePricesView(p);
        uint256 cv = CdpInternal.collateralValue(_loadMemPosition(p), prices);
        uint256 weightedRate = ratesConfig.baseInterestRate;
        if (cv > 0) {
            uint256 accumRate = 0;
            for (uint256 i = 0; i < p.collateral_assets.length; ++i) {
                CdpInternal.CAsset storage entry = p.collateral_assets[i];
                uint256 px = i < prices.length ? prices[i] : 0;
                uint256 assetV = MembraneMath.mulRatio(
                    px, entry.asset_amount, MembraneConstants.DECIMAL_FRACTIONAL
                );
                uint256 weight = MembraneMath.mulRatio(assetV, MembraneConstants.DECIMAL_FRACTIONAL, cv);
                accumRate += MembraneMath.mulRatio(
                    currentAdaptiveRate[entry.asset_denom], weight, MembraneConstants.DECIMAL_FRACTIONAL
                );
            }
            if (accumRate > 0) weightedRate = accumRate;
        }
        // [/STEP 2]

        // [STEP 3: compose effective rate via CdpInternal (clamp to min/max).]
        rate = CdpInternal.computeBorrowRate(weightedRate, ratesConfig);
        // [/STEP 3]
    }

    // -----------------------------------------------------------------
    // Adaptive-rate destination — avoidance-rate seam (W1 Stage 3)
    // -----------------------------------------------------------------

    /// @notice Refresh `currentAdaptiveRate[denom]` toward the avoidance-rate
    ///         DESTINATION, then exponentially smooth.
    /// @dev    DESTINATION SWAP (W1 Stage 3, 2026-07-21 — HP-35 / HP-35b):
    ///         the destination used to be the average of LtvDisco's
    ///         comparative-supply lender tally and the TVL-standardized
    ///         insurance ratio (`specs/AUTONOMOUS_COLLATERAL.md` §4). That
    ///         logic is DELETED. The destination is now the AVOIDANCE RATE
    ///         read from the wired `IAvoidanceRateSource`, or
    ///         `ratesConfig.baseInterestRate` when no source is wired (the
    ///         pre-W3 config fallback). The destination is clamped into
    ///         [minAdaptiveRate, maxAdaptiveRate] and fed to the UNCHANGED
    ///         exponential smoothing (`CdpInternal.adaptiveSmoothRate`,
    ///         Rust `rates.rs:60-109`). The fixed-rate segment machinery,
    ///         per-position accrual and min/max clamps are unchanged.
    ///
    ///         REVERT-VS-NO-OP: once a source is wired, a reverting
    ///         `avoidanceRate()` HARD-REVERTS this refresh (and the
    ///         borrow/accrual flow that triggered it) — no silent fallback.
    ///         A wired-but-broken rate source must be visible, consistent
    ///         with the repo's revert-vs-no-op policy for safety-critical
    ///         reads. The pre-W3 unwired path (config fallback) cannot
    ///         revert, so bootstrap flows stay safe.
    function _refreshAdaptiveRate(bytes32 denom) internal {
        uint64 nowTs = uint64(block.timestamp);

        // [STEP 1: destination = avoidance rate (wired source) OR the config
        //          fallback `baseInterestRate` (pre-W3 state). A wired source
        //          that reverts propagates deliberately — no try/catch.]
        address src = avoidanceRateSource;
        uint256 destination = src != address(0)
            ? IAvoidanceRateSource(src).avoidanceRate()
            : ratesConfig.baseInterestRate;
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
        uint64 lastTs = rateLastAccruedAt[denom];
        uint256 elapsed = lastTs == 0 ? 0 : (nowTs > lastTs ? nowTs - lastTs : 0);
        uint256 smoothed = CdpInternal.adaptiveSmoothRate(
            currentAdaptiveRate[denom],
            destination,
            elapsed,
            ratesConfig.minAdaptiveRate,
            ratesConfig.maxAdaptiveRate,
            ratesConfig.adjustmentSpeed
        );
        // [/STEP 3]

        currentAdaptiveRate[denom] = smoothed;
        rateLastAccruedAt[denom] = nowTs;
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
        if (fieldId == bytes32("cdp.liq_fee")) {
            uint256 v = abi.decode(newValue, (uint256));
            if (v > MembraneConstants.MAX_LIQ_FEE) revert LiqFeeAboveCap(v, MembraneConstants.MAX_LIQ_FEE);
            liqFee = v;
        } else if (fieldId == bytes32("cdp.affiliate_fee_max")) {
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
