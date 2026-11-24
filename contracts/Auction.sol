// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {MembraneAccessControl} from "./lib/AccessControl.sol";
import {MembraneConstants} from "./lib/Constants.sol";
import {MembraneMath} from "./lib/Math.sol";
import {Tokenfactory} from "./lib/Tokenfactory.sol";
import {AuctionInvariants} from "./invariants/AuctionInvariants.sol";

/// @title ICdpShortfallHandler
/// @notice Phase D cross-organ stub. When set, the Auction calls back to the
///         CDP at MBRNSale termination so the cascade can re-enter at step 3
///         with the (`reservedCdt - cdt_fulfilled`) shortfall as residual.
///         Source: `contracts/Cdp.sol` — `handleAuctionShortfall(asset,
///         shortfall)`. Default address(0) ⇒ no-op (Phase C wiring).
interface ICdpShortfallHandler {
    function handleAuctionShortfall(bytes32 asset, uint256 shortfall) external;
}

/// @title ILtvDiscoMbrnSink
/// @notice Phase D cross-organ stub. The LTV-Disco organ owns the pool of
///         MBRN that backs the auction; on each fill the Auction calls into
///         Disco to settle the MBRN payout to the buyer and apply the
///         per-asset deposit slash. Source: `contracts/LtvDisco.sol` —
///         `sendMBRNForSale(asset, mbrnAmount, buyer)`. Default address(0)
///         ⇒ MBRN flow is recorded as accounting only (no external transfer).
interface ILtvDiscoMbrnSink {
    function sendMBRNForSale(bytes32 asset, uint256 mbrnAmount, address buyer) external;

    function clearBadDebtFreeze(bytes32 asset, uint256 cdtFulfilled) external;
}

/// @title IRevDistRevenueRouter
/// @notice REMEDIATION (AUC-D-01): RevenueDistributor entrypoint used by
///         `swapForFee` to forward swap proceeds. RevDist owns the four-way
///         split (junior / senior / disco / reserve) and is the canonical
///         router per BAD_DEBT_WATERFALL §1.
/// @dev    Defined locally as a minimal slice of
///         `interfaces/IPhaseD.sol#IRevDistRecordRevenue` so Auction does
///         not need the full interfaces import. Default `address(0)` ⇒
///         legacy "hold CDT and admin-sweep" mode (pre-AUC-D-01).
interface IRevDistRevenueRouter {
    function recordRevenue(bytes32 asset, uint256 amount) external;
}

/// @title IDebtBurnSite
/// @notice REMEDIATION (A-D-09): Debt-contract entrypoint used by
///         `fulfillBadDebt` to forward applied CDT to the canonical burn
///         site. The Debt contract pulls the CDT and burns it against
///         outstanding `cdt_minted`.
/// @dev    Defined locally as a minimal slice of
///         `interfaces/IPhaseD.sol#IDebtBurnAgainstBadDebt`. Default
///         `address(0)` ⇒ legacy mode (Auction holds the CDT after
///         settlement — pre-A-D-09).
interface IDebtBurnSite {
    function burnAgainstBadDebt(uint256 amount) external;
}

/// @title ICdpBlacklistExtraction
/// @notice Net-new (PORT NOTE: no Quint parity) cross-organ stub for the
///         blacklist auction — generalized from its USDC-only origin to ANY
///         collateral denom observed issuer-frozen. The CDP holds per-position
///         multi-token custody clones; the Auction reads their frozen state
///         (live issuer probe OR the CDP's engine-recorded observation),
///         quotes the lot at oracle value, and on settlement asks the CDP to
///         repay the position's debt with the proceeds + detach the clone
///         (sold path) or route the position into the bad-debt cycle (unsold
///         path). Default `address(0)` ⇒ the blacklist auction is disabled.
interface ICdpBlacklistExtraction {
    function isPositionCollateralFrozen(uint256 positionId) external view returns (bool);
    /// @dev `fullyPriced` is FALSE when any frozen entry with a non-zero
    ///      deliverable amount resolved to a ZERO oracle price — i.e. the CDP
    ///      could not VALUE it, as distinct from valuing it at nothing. When it
    ///      is false, `faceValue` is a lower bound: it must never be used to
    ///      reduce a charge, and never to JUSTIFY one either — a start quote
    ///      taken with this flag false is recorded as untrustworthy
    ///      (`BlacklistAuction.startFullyPriced`) and settlement refuses
    ///      rather than charge off it. See {Auction._effectiveFrozenFace}.
    function quoteFrozenAuction(uint256 positionId)
        external
        view
        returns (address clone, uint256 faceValue, address positionOwner, bool fullyPriced);
    function extractFrozenCollateral(uint256 positionId, address winner, uint256 proceeds, address sendExcessTo)
        external;
    function routeFrozenToBadDebt(uint256 positionId) external;
}

/// @title  Auction
/// @notice Solidity port of `specs/quint/organs/auction.qnt` (398 lines).
///         Hosts (a) per-asset fee auctions decayed via a discount curve and
///         (b) the singleton MBRN-sale path used by the bad-debt waterfall
///         (`specs/BAD_DEBT_WATERFALL.md`). The Rust `DebtAuction` Item is
///         dropped entirely per port plan.
/// @dev    Two-auction model (mirrors qnt:93-95):
///         - `feeAuctions` map keyed by auction-asset denom.
///         - `mbrnSale` singleton (qnt models this as `Option[MBRNSale]`;
///           we represent it via `mbrnSaleActive` flag + `mbrnSale` struct).
///         The MBRN sale is driven by a discount curve only — no TWAP, no
///         oracle (BAD_DEBT_WATERFALL §2.4). On termination (MBRN exhausted
///         OR bad debt covered) the contract notifies the CDP via
///         `ICdpShortfallHandler.handleAuctionShortfall(asset, shortfall)`.
///         The MBRN payout to the buyer is settled by the LtvDisco sink.
///         No `_assertRateAssurance` hook — Auction has no rate-assurance
///         per the port plan; invariants run from the Foundry handler only.
///
///         REMEDIATION NOTES (2026-05-10 audit pass; findings + parity):
///         - AUC-C-01 / A-D-01: `swapForFee` now PULLS the CDT-quoted `paid`
///           from the caller AND PUSHES `payout` of the fee asset to them.
///           A per-denom `feeAssetToken` registry resolves bytes32 ↦ IERC20.
///           AUC-D-01 (DONE): `swapForFee` forwards gross CDT proceeds to the
///           RevenueDistributor, which owns the junior/senior/disco/reserve
///           four-way split. While the router is unwired (pre-launch), proceeds
///           are tracked per-denom and SWEPT to the router the moment it is
///           wired at `initialize` (`_sweepHeldProceedsToRouter`), so nothing is
///           left for an admin sweep.
///         - AUC-C-02 / A-D-03: `clearBadDebtFreeze` is now called on BOTH
///           termination edges (MBRN exhausted OR CDT covered) AND on
///           admin `removeAuction` paths, before allocation deletion.
///         - AUC-M-01 / A-D-04: `removeAuction` / `_clearMBRNSale` now
///           lifts every active per-asset freeze via the sink before wipe.
///         - AUC-M-03 / A-D-05: `startAuction` PULLS the fee asset from
///           the caller (Translation Rule 1). Token registry mapped via
///           `setFeeAssetToken`. When unmapped, the pre-existing trusted-
///           push convention is retained (back-compat with test harnesses).
///         - A-D-08: `startMBRNSale` now ACCUMULATES `mbrnAllocated` and
///           `cdtBadDebt` when the asset has an existing allocation,
///           matching Rust `start_mbrn_sale` (contracts.rs:891-905).
///         - AUC-Mn-02: internal-loop recursion replaces self-CALL; the
///           re-entry surface is closed and gas drops.
///         - `ReentrancyGuard` added on every external buyer-facing path
///           since `feeAssetToken[denom]` admits arbitrary ERC20s
///           (potentially ERC777/1363 with callbacks).
contract Auction is MembraneAccessControl, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // -----------------------------------------------------------------
    // Constants — qnt:26-35
    // -----------------------------------------------------------------

    /// @notice Hard caps lifted from `auction.qnt:26-35`. They bound the
    ///         governance-tunable knobs at config-write and runtime.
    uint256 public constant MIN_DISCOUNT_PCT = 1e16; // 1%
    uint256 public constant MAX_DISCOUNT_PCT = 1e17; // 10%
    uint256 public constant MIN_DISCOUNT_INCREASE = 1e16; // 1%
    uint256 public constant MAX_DISCOUNT_INCREASE = 5e16; // 5%
    uint256 public constant MIN_TIMEFRAME_S = 10;
    uint256 public constant MAX_TIMEFRAME_S = 300;
    uint256 public constant MIN_TWAP_TIMEFRAME_M = 60;
    uint256 public constant MAX_TWAP_TIMEFRAME_M = 480;

    /// @notice qnt:35 — recursive `BuySuppliedMBRN` bound.
    uint256 public constant MAX_BUY_RECURSION_DEPTH = 3;

    /// @notice qnt:129 — discount saturation cap (99%).
    uint256 public constant DISCOUNT_CAP = 99e16;

    // -----------------------------------------------------------------
    // Types — qnt:40-88
    // -----------------------------------------------------------------

    /// @notice qnt:45-50 — per-asset fee auction record.
    struct FeeAuction {
        bytes32 auctionAssetDenom;
        uint256 auctionAssetAmount;
        uint64 auctionStartTime;
        bool exists;
    }

    /// @notice qnt:52-58 — per-asset bad-debt allocation inside a sale.
    struct AssetBadDebtAllocation {
        bytes32 asset;
        uint256 mbrnAllocated;
        uint256 mbrnUsed;
        uint256 cdtBadDebt;
        uint256 cdtFulfilled;
    }

    /// @notice qnt:60-66 — singleton MBRN sale state.
    struct MBRNSale {
        uint256 maxCdt;
        uint256 cdtFulfilled;
        uint64 auctionStartTime;
        address supplier;
    }

    /// @notice Net-new (PORT NOTE: no Quint parity). A Dutch auction that sells
    ///         ALL of a position's frozen (blacklisted) USDC for CDT. Proceeds
    ///         repay the position's debt; any excess goes to `sendExcessTo`.
    ///         Keyed by the source position id (one per position).
    struct BlacklistAuction {
        uint256 sourcePositionId;
        address custodyClone;
        // CDT-denominated oracle value of the frozen lot at START. NOT a
        // ceiling and NOT the charge — see {_effectiveFrozenFace}. It is the
        // LAST-TRUSTWORTHY-NUMBER FALLBACK, used only when the lot cannot be
        // valued live, because a degraded oracle must not discount the charge
        // for a set that is still delivered in full. It is meaningful ONLY
        // together with `startFullyPriced` below; read the two as one value.
        uint256 frozenFaceValue;
        // Was the START quote itself a valuation, or a lower bound? FALSE ⇒
        // `frozenFaceValue` was taken while at least one deliverable frozen
        // entry had no usable oracle price, so it UNDERSTATES the lot and is
        // not a number this contract may ever charge off. The flag is stamped
        // rather than the start being refused because {startBlacklistAuction}
        // is the ONLY door into the bad-debt write-off (see the ZERO-FACE
        // ESCAPE there): refusing a degraded start would strand the position.
        bool startFullyPriced;
        address sendExcessTo; // proceeds above the position's debt (default: owner)
        uint64 auctionStartTime;
        uint64 auctionEndTime; // past this, unsettled ⇒ failed ⇒ bad-debt route
        bool exists;
    }

    /// @notice qnt:68-88 — auctioneer config. Mutable via timelocked
    ///         `requestConfigChange` / `executeConfigChange`.
    struct Config {
        bytes32 mbrnDenom;
        bytes32 cdtDenom;
        bytes32 desiredAsset;
        address positionsContract;
        address stakingContract;
        uint256 twapTimeframeM;
        uint256 initialDiscount;
        uint256 discountIncreaseTimeframeS;
        uint256 discountIncrease;
        bool sendToStakers;
        uint256 delayWindowM;
    }

    // -----------------------------------------------------------------
    // State — qnt:93-96
    // -----------------------------------------------------------------

    Config public config;

    /// @notice qnt:94 — `Denom -> FeeAuction`.
    mapping(bytes32 => FeeAuction) public feeAuctions;

    /// @notice qnt:95 — `Option[MBRNSale]`. The optional aspect is modeled
    ///         via `mbrnSaleActive`.
    MBRNSale public mbrnSale;
    bool public mbrnSaleActive;

    /// @notice The MBRN sale's per-asset allocation list. Quint uses
    ///         `List[AssetBadDebtAllocation]`; we use an `assets[]` array +
    ///         `allocByAsset` map for O(1) lookup, plus an `assetExists`
    ///         flag so we can distinguish "no allocation" from "allocation
    ///         removed".
    bytes32[] internal saleAssets;
    mapping(bytes32 => AssetBadDebtAllocation) internal saleAlloc;
    mapping(bytes32 => bool) internal saleAssetActive;

    /// @notice Phase D cross-organ targets. Default address(0); when set,
    ///         the Auction makes the matching cross-organ call. When unset,
    ///         the call is skipped (Phase C wiring).
    ICdpShortfallHandler public cdpShortfallHandler;
    ILtvDiscoMbrnSink public ltvDiscoSink;

    /// @notice REMEDIATION (AUC-D-01): the RevenueDistributor that owns the
    ///         four-way split (junior / senior / disco / reserve) per
    ///         BAD_DEBT_WATERFALL §1. `swapForFee` forwards swap proceeds
    ///         here. Default `address(0)` ⇒ legacy "hold CDT + admin-sweep"
    ///         mode (the AUC-D-01 PARTIAL state — owner can pocket proceeds).
    IRevDistRevenueRouter public revenueRouter;

    /// @notice AUC-D-01 completion: CDT proceeds accumulated per fee-denom while
    ///         the router is unwired (legacy mode). When the router is wired at
    ///         `initialize`, these are swept to it (recordRevenue per denom) so
    ///         no legacy proceeds are left for an admin sweep. `_heldDenoms`
    ///         is the iterable key set (mappings aren't enumerable).
    mapping(bytes32 => uint256) public heldProceeds;
    bytes32[] internal _heldDenoms;

    /// @notice REMEDIATION (A-D-09): the Debt contract — the canonical site
    ///         for burning CDT against outstanding `cdt_minted`. Default
    ///         `address(0)` ⇒ legacy mode (Auction retains CDT post-
    ///         fulfillment — pre-A-D-09). Set via `setDebtBurnSite`.
    IDebtBurnSite public debtBurnSite;

    /// @notice The CDT ERC20 (auction-side; pulled from buyers on
    ///         `buySuppliedMBRN`).
    IERC20 public immutable cdt;

    /// @notice Authority gates for `startMBRNSale`. The Quint spec auths
    ///         `sender == config.ltv_disco_contract`. We mirror with a
    ///         settable `ltvDiscoContract`; default address(0) means
    ///         StartMBRNSale cannot fire, matching the Quint `None` arm.
    address public ltvDiscoContract;

    /// @notice REMEDIATION (AUC-C-01): per-denom ERC20 registry. The Quint
    ///         spec keys fee-auction assets by `bytes32` denom; on EVM the
    ///         transfer side requires a concrete ERC20. Admin-managed via
    ///         `setFeeAssetToken`. Setting to `address(0)` keeps the legacy
    ///         "trusted top-up / accounting-only" mode on `startAuction`;
    ///         `swapForFee` will revert until a token is mapped.
    mapping(bytes32 => IERC20) public feeAssetToken;

    // -----------------------------------------------------------------
    // USDC blacklist auction (net-new; PORT NOTE: no Quint parity)
    // -----------------------------------------------------------------

    /// @notice CDP cross-organ target for the blacklist auction. Default
    ///         address(0) ⇒ blacklist auctions disabled. Owner-set.
    ICdpBlacklistExtraction public cdpBlacklistExtraction;

    /// @notice Per-position frozen-USDC auction (keyed by source position id).
    mapping(uint256 => BlacklistAuction) public blacklistAuctions;

    /// @notice How long a blacklist auction stays open before it can be
    ///         concluded unsold and routed to the bad-debt cycle. Owner-set;
    ///         defaults to 7 days. Bounded by [1h, 30d].
    uint64 public blacklistAuctionDuration = 7 days;

    uint64 internal constant MIN_BLACKLIST_AUCTION_DURATION = 1 hours;
    uint64 internal constant MAX_BLACKLIST_AUCTION_DURATION = 30 days;

    // -----------------------------------------------------------------
    // Errors
    // -----------------------------------------------------------------

    error InvalidConfig();
    error NotAuthorized();
    error CdtAuctionForbidden();
    error AuctionNotFound(bytes32 denom);
    error MBRNSaleAlreadyActive();
    error NoActiveMBRNSale();
    error NoActiveAllocation(bytes32 asset);
    error NoActiveAllocations();
    error RecursionDepthExceeded(uint256 depth);
    error SelfCallRequired();
    error ZeroAmount();
    error MbrnUsedAboveAllocation(bytes32 asset, uint256 attempted, uint256 cap);
    error UnknownConfigField(bytes32 fieldId);
    error DiscountOutOfRange(uint256 value, uint256 min, uint256 max);
    error TimeframeOutOfRange(uint256 value, uint256 min, uint256 max);
    error TwapOutOfRange(uint256 value, uint256 min, uint256 max);
    /// @notice REMEDIATION (AUC-C-01): raised when a swap targets a denom
    ///         that has no concrete ERC20 mapping. Admin must call
    ///         `setFeeAssetToken(denom, IERC20(...))` before swaps can
    ///         settle on-chain.
    error FeeAssetUnmapped(bytes32 denom);
    /// @notice REMEDIATION (AUC-D-01): `sweepCdtTo` is gated on the
    ///         revenue router being unset; once a router is wired the
    ///         only legitimate exit for swap proceeds is the four-way split
    ///         inside `swapForFee`.
    error RouterAlreadyWired();

    // USDC blacklist auction (net-new)
    error BlacklistAuctionDisabled();
    error BlacklistAuctionActive(uint256 positionId);
    error BlacklistAuctionNotFound(uint256 positionId);
    error CollateralNotFrozen(uint256 positionId);
    error NothingToAuction(uint256 positionId);
    error BlacklistAuctionExpired(uint256 positionId);
    error BlacklistAuctionStillLive(uint256 positionId);
    error BlacklistAuctionDurationOutOfRange(uint64 value);
    error CloneStillFrozen(uint256 positionId);
    error BlacklistPriceAboveMax(uint256 positionId, uint256 price, uint256 maxPrice);
    /// @dev NEITHER the live quote NOR the start snapshot is a valuation, so
    ///      there is no honest number to charge. DISTINCT FROM
    ///      {NothingToAuction}, which is a lot priced at zero — see
    ///      {_effectiveFrozenFace}.
    error BlacklistLotUnpriceable(uint256 positionId);

    // =================================================================
    // Runtime invariant violation errors (PHASE-N1).
    // =================================================================

    error InvariantViolation_inv_discount_initial_bounded();
    error InvariantViolation_inv_discount_increase_bounded();
    error InvariantViolation_inv_timeframe_bounded();
    error InvariantViolation_inv_twap_bounded();
    error InvariantViolation_inv_no_cdt_in_fee_auctions();
    error InvariantViolation_inv_owner_governance_distinct();
    error InvariantViolation_inv_no_unilateral_capital_loss_path_AU();
    error InvariantViolation_inv_mbrn_sale_summed_consistent();

    // -----------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------

    event AuctionStarted(bytes32 indexed denom, uint256 newAmount, uint256 totalAmount, uint64 startTime);
    event FeeSwap(address indexed buyer, bytes32 indexed denom, uint256 paid, uint256 payout, uint256 remaining);
    event AuctionRemoved(bytes32 indexed denom);
    event MBRNSaleStarted(address indexed supplier, bytes32 indexed asset, uint256 maxCdt, uint256 mbrnAllocation);
    event BadDebtFulfilled(
        address indexed payer, bytes32 indexed asset, uint256 applied, uint256 refund, bool assetClosed
    );
    event MBRNBought(address indexed buyer, bytes32 indexed asset, uint256 mbrnPaid, uint256 cdtBurned, uint256 depth);
    event MBRNSaleTerminated(bytes32 indexed asset, uint256 reservedCdt, uint256 cdtFulfilled, uint256 shortfall);
    event MBRNSaleCleared();
    event CdpShortfallHandlerUpdated(address previous, address current);
    event LtvDiscoSinkUpdated(address previous, address current);
    event LtvDiscoContractUpdated(address previous, address current);
    event FeeAssetTokenUpdated(bytes32 indexed denom, address previous, address current);
    event CdtSwept(address indexed to, uint256 amount);
    /// @notice REMEDIATION (AUC-D-01): emitted when `swapForFee` forwards the
    ///         pulled CDT proceeds to the RevenueDistributor four-way router.
    event ProceedsForwardedToRevDist(bytes32 indexed denom, address indexed router, uint256 amount);
    /// @notice REMEDIATION (AUC-D-01): emitted whenever the proceeds router
    ///         is not wired and CDT remains in this contract (legacy mode).
    event ProceedsHeldForSweep(bytes32 indexed denom, uint256 amount);
    /// @notice REMEDIATION (A-D-09): emitted when `fulfillBadDebt` forwards
    ///         the applied CDT to the Debt contract for burn-against-debt.
    event BadDebtBurned(bytes32 indexed asset, uint256 amount);
    event RevenueRouterUpdated(address previous, address current);
    event DebtBurnSiteUpdated(address previous, address current);

    // USDC blacklist auction (net-new)
    event CdpBlacklistExtractionUpdated(address previous, address current);
    event BlacklistAuctionDurationUpdated(uint64 previous, uint64 current);
    event BlacklistAuctionStarted(
        uint256 indexed positionId, address indexed clone, uint256 faceValue, address sendExcessTo, uint64 endTime
    );
    event BlacklistAuctionSettled(uint256 indexed positionId, address indexed winner, uint256 price);
    event BlacklistAuctionCancelled(uint256 indexed positionId);
    event BlacklistAuctionConcludedUnsold(uint256 indexed positionId);

    // -----------------------------------------------------------------
    // Constructor
    // -----------------------------------------------------------------

    constructor(address owner_, address governance_, IERC20 cdt_, Config memory cfg) {
        _initAccessControl(owner_, governance_);
        if (address(cdt_) == address(0)) revert InvalidConfig();
        _validateConfig(cfg);
        cdt = cdt_;
        config = cfg;
    }

    // -----------------------------------------------------------------
    // External — fee auction surface (qnt:191-264)
    // -----------------------------------------------------------------

    /// @notice qnt:191-224 StartAuction. `owner | positions | staking` may
    ///         start (or top up) a fee auction for `denom` with `amount`.
    /// @dev    CDT is forbidden as the auction asset (`inv_no_cdt_in_fee_auctions`).
    /// @dev    REMEDIATION (AUC-M-03 / A-D-05 / Translation Rule 1): the
    ///         function PULLS `amount` of the registered fee asset from
    ///         the caller. When `feeAssetToken[denom] == address(0)` the
    ///         contract operates in "trusted top-up" mode — caller is
    ///         assumed to have pre-pushed the asset out-of-band (matches
    ///         the legacy pre-audit behavior to preserve back-compat with
    ///         existing test harnesses). Production deploys MUST register
    ///         the token first.
    ///         Rust ref: contracts.rs:257-262 `start_auction`.
    function startAuction(bytes32 denom, uint256 amount) external nonReentrant {
        // [STEP 1: auth — owner / positions / staking only.]
        if (
            msg.sender != owner && msg.sender != config.positionsContract && msg.sender != config.stakingContract
        ) revert NotAuthorized();
        // [STEP 2: CDT is forbidden as fee-auction asset
        //          (inv_no_cdt_in_fee_auctions).]
        if (denom == config.cdtDenom) revert CdtAuctionForbidden();
        if (amount == 0) revert ZeroAmount();
        // [/STEP 2]

        // [STEP 3: pull the fee asset from the caller (Translation Rule 1).
        //          When unmapped we trust the pre-push convention used by
        //          test harnesses and Phase C wiring; production deploys
        //          MUST register the token first.
        //          PORT NOTE: Rust uses Cosmos `info.funds`; we use
        //          SafeERC20 `transferFrom`. Equivalent net effect.]
        IERC20 token = feeAssetToken[denom];
        if (address(token) != address(0)) {
            token.safeTransferFrom(msg.sender, address(this), amount);
        }
        // [/STEP 3]

        // [STEP 4: accumulate or create the auction record.
        //          WHY (qnt:191-224): top-up is allowed; preserves the
        //          original start time so the discount curve advances
        //          continuously.]
        FeeAuction storage a = feeAuctions[denom];
        if (a.exists) {
            a.auctionAssetAmount += amount;
        } else {
            feeAuctions[denom] = FeeAuction({
                auctionAssetDenom: denom,
                auctionAssetAmount: amount,
                auctionStartTime: uint64(block.timestamp),
                exists: true
            });
        }
        // [/STEP 4]

        emit AuctionStarted(denom, amount, feeAuctions[denom].auctionAssetAmount, feeAuctions[denom].auctionStartTime);
        _checkInvariants();
    }

    /// @notice qnt:226-264 SwapForFee. Buyer pays `paid` CDT (the quote
    ///         asset on the port — Rust's full oracle-driven `desired_asset`
    ///         path is partially elided per BAD_DEBT_WATERFALL §2.4) and
    ///         receives `payout = min(auction.amount, (1 - d) * paid)` of
    ///         `denom`.
    /// @dev    The fee auction is removed when its remaining amount is
    ///         ≤ 1 (qnt:248).
    /// @dev    REMEDIATION (AUC-C-01 / A-D-01): pulls `paid` CDT, pushes
    ///         `payout` fee asset.
    /// @dev    REMEDIATION (AUC-D-01): once a `revenueRouter` is wired the
    ///         gross CDT proceeds are forwarded to
    ///         `IRevDistRevenueRouter.recordRevenue(denom, paid)` immediately
    ///         after the pull. RevDist owns the four-way split (junior /
    ///         senior / disco / reserve) per BAD_DEBT_WATERFALL §1, so by
    ///         delegating to it the Auction reuses the verified router
    ///         logic. When the router is unset the call falls back to the
    ///         legacy "hold CDT for admin sweep" mode (`sweepCdtTo`).
    ///         Rust ref: contracts.rs:559-628
    ///         `swap_with_the_contracts_desired_asset`.
    function swapForFee(bytes32 denom, uint256 paid) external nonReentrant returns (uint256 payout) {
        // [STEP 1: load + sanity-check the auction record.]
        FeeAuction memory a = feeAuctions[denom];
        if (!a.exists) revert AuctionNotFound(denom);
        if (paid == 0) revert ZeroAmount();
        // The fee asset MUST be wired before swaps can settle. Pre-existing
        // accounting drift (AUC-C-01) is closed by this guard — `swapForFee`
        // can no longer drain the auction-amount accumulator without
        // actually moving tokens.
        IERC20 feeToken = feeAssetToken[denom];
        if (address(feeToken) == address(0)) revert FeeAssetUnmapped(denom);
        // [/STEP 1]

        // [STEP 2: compute discount + payout.
        //          qnt:121-131 discount ratio at now.
        //          payout = floor((1 - d) * paid) clamped to auction balance.]
        uint256 d = _getDiscountRatio(a.auctionStartTime);
        uint256 effFactor;
        unchecked {
            // d ≤ DISCOUNT_CAP < 1e18, so 1e18 - d is always positive.
            effFactor = MembraneConstants.DECIMAL_FRACTIONAL - d;
        }
        uint256 grossPayout = MembraneMath.mulRatio(paid, effFactor, MembraneConstants.DECIMAL_FRACTIONAL);
        payout = grossPayout > a.auctionAssetAmount ? a.auctionAssetAmount : grossPayout;
        // [/STEP 2]

        // [STEP 3: update state BEFORE the external transfers (CEI).
        //          WHY: dust ≤ 1 wei is treated as drained — qnt:248. Avoids
        //          unbounded micro-auctions on every reduce-to-1 fill.]
        uint256 remaining;
        unchecked {
            remaining = a.auctionAssetAmount - payout;
        }
        if (remaining <= 1) {
            delete feeAuctions[denom];
        } else {
            feeAuctions[denom].auctionAssetAmount = remaining;
        }
        // [/STEP 3]

        // [STEP 4: settle transfers — Translation Rule 1.
        //          Pull CDT (the quote asset on the port; Rust uses
        //          `desired_asset`), then push fee-asset payout.]
        Tokenfactory.pull(cdt, msg.sender, address(this), paid);
        if (payout > 0) {
            feeToken.safeTransfer(msg.sender, payout);
        }
        // [/STEP 4]

        // [STEP 5: REMEDIATION (AUC-D-01) — forward the gross CDT proceeds
        //          to the RevenueDistributor four-way router.
        //          WHY: RevDist is the canonical proceeds router per
        //          BAD_DEBT_WATERFALL §1; it owns the junior / senior /
        //          disco / reserve split (per its `revenueSplit` config) and
        //          is the only contract authorised by the audit to keep the
        //          CDT. Without this hop the owner could pocket proceeds via
        //          the `sweepCdtTo` escape hatch — Audit AUC-D-01.
        //          The `forceApprove` + recordRevenue pattern mirrors how
        //          RevenueDistributor itself forwards CDT to the Transmuter
        //          (see RevenueDistributor.sol:471, :744). recordRevenue
        //          checks `revenueSources[msg.sender]` so this contract MUST
        //          be added to the RevDist allowlist via
        //          `setRevenueSource(auction, true)` before any swap can
        //          settle on-chain. When the router is unset we keep the
        //          CDT (legacy admin-sweep mode) and emit a watch event.]
        IRevDistRevenueRouter router = revenueRouter;
        if (address(router) != address(0)) {
            // forceApprove → recordRevenue pattern. RevDist pulls the CDT
            // from this contract via the allowance set here.
            //
            // PORT NOTE: RevenueDistributor's current `recordRevenue` doesn't
            // pull on its own — the CDT must already sit at the RevDist
            // address before the call. We `safeTransfer` it then call.
            cdt.safeTransfer(address(router), paid);
            router.recordRevenue(denom, paid);
            emit ProceedsForwardedToRevDist(denom, address(router), paid);
        } else {
            // Legacy mode: CDT remains in this contract, tracked per-denom so it
            // can be swept to the router the moment one is wired at `initialize`
            // (AUC-D-01 completion). The watch event still lets off-chain
            // monitoring flag unrouted swaps.
            if (heldProceeds[denom] == 0) _heldDenoms.push(denom);
            heldProceeds[denom] += paid;
            emit ProceedsHeldForSweep(denom, paid);
        }
        // [/STEP 5]

        emit FeeSwap(msg.sender, denom, paid, payout, remaining);
        _checkInvariants();
    }

    /// @notice qnt:396-405 RemoveAuction. `owner | positions` may force-close
    ///         the singleton MBRN sale (clears `mbrnSale`).
    /// @dev    REMEDIATION (AUC-M-01 / A-D-04): the call now propagates a
    ///         `clearBadDebtFreeze` call to the LtvDisco sink for every
    ///         active asset BEFORE the wipe — without this the per-asset
    ///         freezes lock Disco indefinitely.
    function removeAuction() external nonReentrant {
        if (msg.sender != owner && msg.sender != config.positionsContract) revert NotAuthorized();
        _clearMBRNSale();
        emit AuctionRemoved(bytes32(0));
        _checkInvariants();
    }

    // -----------------------------------------------------------------
    // External — MBRN sale surface (qnt:266-394)
    // -----------------------------------------------------------------

    /// @notice qnt:267-297 StartMBRNSale. Auth gate: `sender == ltv_disco`.
    /// @dev    Either creates a fresh sale or appends a new asset allocation
    ///         to the active singleton sale. Per BAD_DEBT_WATERFALL §2.4 the
    ///         hard cap `mbrn_used ≤ mbrn_allocated ≤ mbrn_under_asset_snapshot`
    ///         is established here for `mbrn_allocated` and enforced per fill
    ///         in `buySuppliedMBRN`.
    /// @dev    REMEDIATION (A-D-08): when an asset's allocation already
    ///         exists this now ACCUMULATES `mbrnAllocated` and `cdtBadDebt`
    ///         rather than reverting. Matches Rust `start_mbrn_sale`
    ///         (contracts.rs:891-905). A second CDP cascade can top up an
    ///         in-flight sale's per-asset bad debt; the previous revert
    ///         silently dropped that residual.
    /// @dev    R125: NOT `nonReentrant`. `concludeUnsoldBlacklistAuction`
    ///         holds this contract's guard while the Cdp writes a frozen
    ///         position off, and the Cdp's waterfall has the LtvDisco open its
    ///         MBRN sale here. With the guard, every such write-off reverted
    ///         when the asset had any Disco stake. The caller gate is the
    ///         protection: only the wired LtvDisco reaches this, and it calls
    ///         only from `queueAuction`, which only the Cdp may call.
    // REENTRANCY: intra-protocol callback gated by NotAuthorized (LtvDisco only); nonReentrant would deadlock the cascade
    function startMBRNSale(uint256 maxCdt, bytes32 asset, uint256 mbrnAllocation) external {
        // [STEP 1: auth — only LtvDisco may open / extend sales.]
        if (ltvDiscoContract == address(0) || msg.sender != ltvDiscoContract) revert NotAuthorized();
        if (maxCdt == 0 || mbrnAllocation == 0) revert ZeroAmount();
        // [/STEP 1]

        // [STEP 2: open the sale singleton if not already active.
        //          When already active we bump the singleton's maxCdt
        //          accumulator (qnt:891-905 path).]
        if (!mbrnSaleActive) {
            mbrnSale = MBRNSale({
                maxCdt: maxCdt,
                cdtFulfilled: 0,
                auctionStartTime: uint64(block.timestamp),
                supplier: msg.sender
            });
            mbrnSaleActive = true;
        } else {
            mbrnSale.maxCdt += maxCdt;
        }
        // [/STEP 2]

        // [STEP 3: create or accumulate the per-asset allocation.
        //          WHY (A-D-08): Rust permits subsequent CDP cascades to
        //          top up an existing asset's bad debt during an active
        //          sale; rejecting (the prior port behavior) caused
        //          BAD_DEBT_WATERFALL §2.1 to silently lose data when two
        //          waves of cascade hit the same asset.]
        if (saleAssetActive[asset]) {
            AssetBadDebtAllocation storage existing = saleAlloc[asset];
            existing.mbrnAllocated += mbrnAllocation;
            existing.cdtBadDebt += maxCdt;
        } else {
            saleAlloc[asset] = AssetBadDebtAllocation({
                asset: asset,
                mbrnAllocated: mbrnAllocation,
                mbrnUsed: 0,
                cdtBadDebt: maxCdt,
                cdtFulfilled: 0
            });
            saleAssetActive[asset] = true;
            saleAssets.push(asset);
        }
        // [/STEP 3]

        emit MBRNSaleStarted(msg.sender, asset, maxCdt, mbrnAllocation);
        _checkInvariants();
    }

    /// @notice qnt:300-355 FulfillBadDebt. Buyer sends CDT to settle the
    ///         per-asset allocation; surplus CDT is refunded.
    /// @dev    On full fulfillment for the asset, the allocation is removed
    ///         and the LtvDisco sink is notified to lift the per-asset
    ///         freeze. When the last allocation closes, the sale itself
    ///         clears.
    /// @dev    REMEDIATION (A-D-09): the applied CDT is now FORWARDED to the
    ///         Debt contract via `IDebtBurnSite.burnAgainstBadDebt`. Debt
    ///         pulls the CDT (via the allowance set by `forceApprove` here),
    ///         burns it, and decrements `cdt_minted`. Closes the
    ///         conservation gap where applied CDT was previously stranded
    ///         in this contract. When `debtBurnSite` is unset the CDT stays
    ///         here (legacy pre-A-D-09 mode); admins forward via
    ///         `sweepCdtTo`.
    function fulfillBadDebt(bytes32 asset, uint256 sentCdt)
        external
        nonReentrant
        returns (uint256 applied, uint256 refund)
    {
        // [STEP 1: precondition checks.]
        if (!mbrnSaleActive) revert NoActiveMBRNSale();
        if (!saleAssetActive[asset]) revert NoActiveAllocation(asset);
        if (sentCdt == 0) revert ZeroAmount();
        // [/STEP 1]

        // [STEP 2: compute applied vs refund.
        //          `applied = min(sentCdt, outstandingCdt)`; we pull only
        //          `applied` so the user never over-spends.]
        AssetBadDebtAllocation storage alloc = saleAlloc[asset];
        uint256 outstanding;
        unchecked {
            outstanding = alloc.cdtBadDebt - alloc.cdtFulfilled;
        }
        applied = sentCdt > outstanding ? outstanding : sentCdt;
        unchecked {
            refund = sentCdt - applied;
        }
        // [/STEP 2]

        // [STEP 3: pull only the applied CDT.
        //          Equivalent to qnt's "pull sentCdt then refund (sentCdt -
        //          applied)"; we collapse the round-trip so `refund` is
        //          informational and net transfer = applied.]
        Tokenfactory.pull(cdt, msg.sender, address(this), applied);

        alloc.cdtFulfilled += applied;
        mbrnSale.cdtFulfilled += applied;
        bool assetDone = alloc.cdtFulfilled >= alloc.cdtBadDebt;
        // [/STEP 3]

        emit BadDebtFulfilled(msg.sender, asset, applied, refund, assetDone);

        // [STEP 4: REMEDIATION (A-D-09) — forward the applied CDT to the
        //          Debt contract for burn-against-debt.
        //          WHY: BAD_DEBT_WATERFALL §2.3 requires the applied CDT to
        //          be destroyed against outstanding `cdt_minted`. Without
        //          this hop the CDT stranded here and the system relied on
        //          out-of-contract reconciliation, which the audit (A-D-09)
        //          flagged as fragile. The `forceApprove` → burn pattern
        //          mirrors RevenueDistributor.sol:744 — atomic allowance
        //          then call.
        //          When `debtBurnSite` is unset we leave the CDT here for
        //          back-compat (legacy pre-A-D-09 deploys; admin sweeps
        //          via `sweepCdtTo`).]
        if (applied > 0 && address(debtBurnSite) != address(0)) {
            cdt.forceApprove(address(debtBurnSite), applied);
            debtBurnSite.burnAgainstBadDebt(applied);
            // Defensive: drop any residual allowance after the call so a
            // mis-behaving burn-site cannot drift the accounting later.
            cdt.forceApprove(address(debtBurnSite), 0);
            emit BadDebtBurned(asset, applied);
        }
        // [/STEP 4]

        // [STEP 5: on full fulfillment, terminate the asset allocation
        //          AND lift the Disco freeze. The freeze-lift uses the
        //          allocation's `cdtFulfilled` (post-update) — matches
        //          Rust `clear_bad_debt_freeze` semantics. qnt:335-337.]
        if (assetDone) {
            uint256 cdtFulfilledLocal = alloc.cdtFulfilled;
            _terminateAsset(asset, alloc.mbrnAllocated, alloc.mbrnUsed, cdtFulfilledLocal);
            if (address(ltvDiscoSink) != address(0)) {
                ltvDiscoSink.clearBadDebtFreeze(asset, cdtFulfilledLocal);
            }
        }
        // [/STEP 5]
        _checkInvariants();
    }

    /// @notice qnt:358-394 BuySuppliedMBRN. Buyer purchases MBRN at the
    ///         current discount; recursion across allocations is bounded by
    ///         `MAX_BUY_RECURSION_DEPTH = 3`.
    /// @param  depth          recursion depth; external callers pass 0.
    /// @param  buyerOverride  set to non-zero only on self-recursion (kept
    ///                        for ABI back-compat; ignored on internal-loop).
    /// @param  sentCdt        CDT the buyer is paying.
    /// @dev    REMEDIATION (AUC-Mn-02): the recursive carry across
    ///         allocations is implemented as an INTERNAL loop over `_buy`
    ///         rather than an external self-CALL. This (a) avoids the
    ///         nonReentrant-self-collision, (b) removes the re-entry
    ///         surface entirely, (c) saves ~2300 gas per recursion. The
    ///         `buyerOverride` / `SelfCallRequired` guards remain for ABI
    ///         back-compat but are functionally dead in the new shape.
    function buySuppliedMBRN(uint256 depth, address buyerOverride, uint256 sentCdt)
        external
        nonReentrant
        returns (uint256 mbrnPaid, uint256 cdtUsed)
    {
        // [STEP 1: preconditions & buyer resolution.]
        if (!mbrnSaleActive) revert NoActiveMBRNSale();
        if (depth > MAX_BUY_RECURSION_DEPTH) revert RecursionDepthExceeded(depth);
        bool recursiveCall = buyerOverride != address(0);
        // WHY (back-compat): the legacy external self-call shape required
        // `msg.sender == address(this)` when `buyerOverride != 0`. The new
        // shape never self-calls externally, so the only way to land here
        // with a non-zero override is a malicious external caller — keep
        // the revert to preserve ABI semantics.
        if (recursiveCall && msg.sender != address(this)) revert SelfCallRequired();
        if (sentCdt == 0) revert ZeroAmount();

        address buyer = recursiveCall ? buyerOverride : msg.sender;

        // Pull the buyer's CDT once at top-level; the internal loop threads
        // the already-held budget through `_buy` without further pulls.
        if (!recursiveCall) {
            Tokenfactory.pull(cdt, msg.sender, address(this), sentCdt);
        }
        // [/STEP 1]

        // [STEP 2: execute one fill against the first-active allocation.]
        (mbrnPaid, cdtUsed) = _buy(depth, buyer, sentCdt);
        // [/STEP 2]

        // [STEP 3: spread any residual budget across remaining allocations
        //          via the INTERNAL loop. Bounds: depth must not exceed
        //          MAX_BUY_RECURSION_DEPTH and the sale must remain active
        //          with an active allocation present.
        //          PORT NOTE: Rust uses recursive SubMsg dispatch
        //          (`buy_supplied_mbrn` calls itself); the EVM port
        //          collapses to a loop. Same termination semantics.]
        uint256 carry;
        unchecked {
            carry = sentCdt - cdtUsed;
        }
        uint256 nextDepth = depth + 1;
        while (
            carry > 0 && nextDepth <= MAX_BUY_RECURSION_DEPTH && mbrnSaleActive
                && _firstActiveAsset() != bytes32(0)
        ) {
            (uint256 stepMbrn, uint256 stepCdt) = _buy(nextDepth, buyer, carry);
            mbrnPaid += stepMbrn;
            cdtUsed += stepCdt;
            // WHY (defensive): if `_buy` returned `stepCdt == 0` (e.g., a
            // dust allocation that consumed 0 CDT), break to prevent
            // infinite iteration. The math caps stepCdt = 0 only when
            // `mbrnLimitedCdt = 0` which means MBRN is fully drained.
            if (stepCdt == 0) break;
            unchecked {
                carry = carry - stepCdt;
                ++nextDepth;
            }
        }
        // [/STEP 3]

        // [STEP 4: refund any unspent CDT at the top-level only.]
        if (!recursiveCall && carry > 0) {
            cdt.safeTransfer(buyer, carry);
        }
        // [/STEP 4]
        _checkInvariants();
    }

    /// @dev Pure-mechanics buy step for one allocation. Pull is the
    ///      caller's responsibility.
    /// @dev REMEDIATION (AUC-C-02 / A-D-03): `clearBadDebtFreeze` is now
    ///      called on BOTH termination edges — MBRN exhausted as well as
    ///      CDT covered — passing the actual `cdtFulfilled` so Disco can
    ///      compute its shortfall correctly.
    function _buy(uint256 depth, address buyer, uint256 sentCdt)
        internal
        returns (uint256 mbrnPaid, uint256 cdtUsed)
    {
        // [STEP A: identify allocation.]
        bytes32 firstActive = _firstActiveAsset();
        if (firstActive == bytes32(0)) revert NoActiveAllocations();

        AssetBadDebtAllocation storage alloc = saleAlloc[firstActive];
        uint256 d = _getDiscountRatio(mbrnSale.auctionStartTime);
        // priceFactor = 1 - d ∈ [1e16, 1e18) since d ≤ DISCOUNT_CAP (99%).
        uint256 priceFactor;
        unchecked {
            priceFactor = MembraneConstants.DECIMAL_FRACTIONAL - d;
        }
        // [/STEP A]

        // [STEP B: compute outstandings.]
        uint256 outstandingMbrn;
        unchecked {
            outstandingMbrn = alloc.mbrnAllocated - alloc.mbrnUsed;
        }
        uint256 outstandingCdt;
        unchecked {
            outstandingCdt = alloc.cdtBadDebt - alloc.cdtFulfilled;
        }
        // [/STEP B]

        // [STEP C: determine cdtUsed by clamping to outstanding cdt AND to
        //          the cdt-equivalent of outstanding MBRN (so we never spend
        //          more CDT than the allocation needs OR than the MBRN
        //          supply backs). qnt:362-368.]
        uint256 mbrnLimitedCdt = MembraneMath.mulRatio(outstandingMbrn, priceFactor, MembraneConstants.DECIMAL_FRACTIONAL);
        cdtUsed = sentCdt;
        if (cdtUsed > outstandingCdt) cdtUsed = outstandingCdt;
        if (cdtUsed > mbrnLimitedCdt) cdtUsed = mbrnLimitedCdt;
        // [/STEP C]

        // [STEP D: compute mbrnPaid = floor(cdtUsed / priceFactor). Floor
        //          is pro-protocol. When cdtUsed was clamped to
        //          mbrnLimitedCdt we restore the exact outstandingMbrn cap
        //          to keep the allocation drainable in finite buys.]
        if (cdtUsed == mbrnLimitedCdt && mbrnLimitedCdt > 0) {
            mbrnPaid = outstandingMbrn;
        } else {
            mbrnPaid = MembraneMath.mulRatio(cdtUsed, MembraneConstants.DECIMAL_FRACTIONAL, priceFactor);
        }
        // [/STEP D]

        // [STEP E: hard-cap invariant (BAD_DEBT_WATERFALL §2.4)
        //          defense-in-depth revert. The on-path math caps
        //          `mbrnPaid ≤ outstandingMbrn` in both branches above.]
        uint256 newUsed = alloc.mbrnUsed + mbrnPaid;
        if (newUsed > alloc.mbrnAllocated) revert MbrnUsedAboveAllocation(firstActive, newUsed, alloc.mbrnAllocated);
        // [/STEP E]

        // [STEP F: mutate state BEFORE external call — CEI.]
        alloc.mbrnUsed = newUsed;
        alloc.cdtFulfilled += cdtUsed;
        mbrnSale.cdtFulfilled += cdtUsed;
        // [/STEP F]

        // [STEP G: external — settle MBRN payout via Disco sink.]
        if (address(ltvDiscoSink) != address(0)) {
            ltvDiscoSink.sendMBRNForSale(firstActive, mbrnPaid, buyer);
        }

        emit MBRNBought(buyer, firstActive, mbrnPaid, cdtUsed, depth);
        // [/STEP G]

        // [STEP H: termination check. REMEDIATION (AUC-C-02 / A-D-03):
        //          freeze-lift fires on EITHER edge. Pass the actual
        //          `cdtFulfilledLocal` so Disco can compute its shortfall
        //          (Rust matches: contracts.rs:1180-1189 walks
        //          `completed_assets` unconditionally).]
        bool mbrnExhausted = alloc.mbrnUsed >= alloc.mbrnAllocated;
        bool cdtCovered = alloc.cdtFulfilled >= alloc.cdtBadDebt;
        if (mbrnExhausted || cdtCovered) {
            uint256 cdtFulfilledLocal = alloc.cdtFulfilled;
            _terminateAsset(firstActive, alloc.mbrnAllocated, alloc.mbrnUsed, cdtFulfilledLocal);
            if (address(ltvDiscoSink) != address(0)) {
                ltvDiscoSink.clearBadDebtFreeze(firstActive, cdtFulfilledLocal);
            }
        }
        // [/STEP H]
    }

    // -----------------------------------------------------------------
    // Admin
    // -----------------------------------------------------------------

    /// @notice One-shot cross-organ wiring (Phase O Stream 3.A). Owner-only,
    ///         callable exactly once. The legacy `setCdpShortfallHandler` /
    ///         `setLtvDiscoSink` / `setLtvDiscoContract` / `setRevenueRouter`
    ///         / `setDebtBurnSite` setters were deleted.
    /// @dev    Args alphabetical. All OPTIONAL — Auction supports the
    ///         legacy "hold CDT and admin-sweep" mode when router/burn-site
    ///         are zero. NOTE: `setFeeAssetToken` (per-asset onboarding)
    ///         stays as a separate owner setter.
    function initialize(
        address cdpShortfallHandler_,
        address debtBurnSite_,
        address ltvDiscoContract_,
        address ltvDiscoSink_,
        address revenueRouter_
    ) external onlyOwner {
        if (_initialized) revert AlreadyInitialized();

        address prevHandler = address(cdpShortfallHandler);
        cdpShortfallHandler = ICdpShortfallHandler(cdpShortfallHandler_);
        emit CdpShortfallHandlerUpdated(prevHandler, cdpShortfallHandler_);

        address prevSink = address(ltvDiscoSink);
        ltvDiscoSink = ILtvDiscoMbrnSink(ltvDiscoSink_);
        emit LtvDiscoSinkUpdated(prevSink, ltvDiscoSink_);

        address prevLtvDisco = ltvDiscoContract;
        ltvDiscoContract = ltvDiscoContract_;
        emit LtvDiscoContractUpdated(prevLtvDisco, ltvDiscoContract_);

        address prevRouter = address(revenueRouter);
        revenueRouter = IRevDistRevenueRouter(revenueRouter_);
        emit RevenueRouterUpdated(prevRouter, revenueRouter_);

        // AUC-D-01 completion: any CDT proceeds held while the router was unwired
        // are swept to the now-wired router, so they cannot be admin-pocketed.
        if (revenueRouter_ != address(0)) {
            _sweepHeldProceedsToRouter(IRevDistRevenueRouter(revenueRouter_));
        }

        address prevBurn = address(debtBurnSite);
        debtBurnSite = IDebtBurnSite(debtBurnSite_);
        emit DebtBurnSiteUpdated(prevBurn, debtBurnSite_);

        _initialized = true;
        emit Initialized(msg.sender);
        _checkInvariants();
    }

    /// @notice REMEDIATION (AUC-C-01): admin-managed registry of
    ///         `bytes32 denom -> IERC20` for fee-auction assets. MUST be
    ///         set before opening an auction whose proceeds you intend to
    ///         actually settle on-chain. Per-asset onboarding — NOT folded
    ///         into `initialize`.
    function setFeeAssetToken(bytes32 denom, IERC20 token) external onlyOwner {
        address prev = address(feeAssetToken[denom]);
        feeAssetToken[denom] = token;
        emit FeeAssetTokenUpdated(denom, prev, address(token));
        _checkInvariants();
    }

    // -----------------------------------------------------------------
    // USDC blacklist auction (net-new; PORT NOTE: no Quint parity)
    // -----------------------------------------------------------------

    /// @notice Wire the CDP cross-organ target for blacklist auctions.
    function setCdpBlacklistExtraction(address target) external onlyOwner {
        address prev = address(cdpBlacklistExtraction);
        cdpBlacklistExtraction = ICdpBlacklistExtraction(target);
        emit CdpBlacklistExtractionUpdated(prev, target);
    }

    /// @notice Set how long a blacklist auction stays open before it can be
    ///         concluded unsold. Bounded to [1h, 30d].
    function setBlacklistAuctionDuration(uint64 duration) external onlyOwner {
        if (duration < MIN_BLACKLIST_AUCTION_DURATION || duration > MAX_BLACKLIST_AUCTION_DURATION) {
            revert BlacklistAuctionDurationOutOfRange(duration);
        }
        uint64 prev = blacklistAuctionDuration;
        blacklistAuctionDuration = duration;
        emit BlacklistAuctionDurationUpdated(prev, duration);
    }

    /// @notice Open a Dutch auction for a position's issuer-frozen collateral
    ///         (any custodied denom, not just USDC).
    ///         Permissionless — safe because the frozen gate is unforgeable by
    ///         a permissionless caller: `isPositionCollateralFrozen` is the
    ///         union of (a) a LIVE staticcall into the issuer's own freeze
    ///         list (Circle/Tether ABIs) and (b) the CDP's recorded
    ///         `observedFrozen` flag, which is writable ONLY inside the
    ///         engine-gated seizure path of a real liquidation, where the
    ///         ERC20 transfer itself failed behind gas-floor and
    ///         recipient-discrimination guards (see `SeizureTransfer`). No
    ///         permissionless entrypoint can plant either signal.
    function startBlacklistAuction(uint256 positionId) external nonReentrant {
        if (address(cdpBlacklistExtraction) == address(0)) revert BlacklistAuctionDisabled();
        if (blacklistAuctions[positionId].exists) revert BlacklistAuctionActive(positionId);
        if (!cdpBlacklistExtraction.isPositionCollateralFrozen(positionId)) revert CollateralNotFrozen(positionId);

        // STAMP THE QUOTE'S TRUSTWORTHINESS, NOT JUST ITS NUMBER. A quote taken
        // while a feed is degraded is a LOWER BOUND; recording it as if it were
        // a valuation is what let a degraded start make an auction
        // permanently cheap (the fallback in {_effectiveFrozenFace} would
        // charge off it for the whole seven-day window, even after the oracle
        // recovered). The start is still ALLOWED while degraded — see the
        // ZERO-FACE ESCAPE below; it is the only route to a write-off.
        (address clone, uint256 faceValue, address positionOwner, bool fullyPriced) =
            cdpBlacklistExtraction.quoteFrozenAuction(positionId);
        // ZERO-FACE-VALUE ESCAPE (owner ruling 2026-08-27). A worthless lot may
        // now OPEN, and this is the only reason the frozen position ever
        // reaches a write-off: `routeFrozenToBadDebt` is `onlyAuction` and
        // `concludeUnsoldBlacklistAuction` requires an EXISTING auction, so
        // rejecting the start here severed the last exit. Two real lots quote
        // 0 — a balance the issuer DESTROYED outright (Tether
        // `destroyBlackFunds`) and a POOLED sub-floor position that owns no
        // clone. Both are unsellable by construction, so the window exists
        // purely to expire into the bad-debt cascade; {settleBlacklistAuction}
        // refuses a zero-face lot outright, which is what keeps this from
        // becoming a free-clone giveaway.

        uint64 endTime = uint64(block.timestamp) + blacklistAuctionDuration;
        blacklistAuctions[positionId] = BlacklistAuction({
            sourcePositionId: positionId,
            custodyClone: clone,
            frozenFaceValue: faceValue,
            startFullyPriced: fullyPriced,
            sendExcessTo: positionOwner,
            auctionStartTime: uint64(block.timestamp),
            auctionEndTime: endTime,
            exists: true
        });
        emit BlacklistAuctionStarted(positionId, clone, faceValue, positionOwner, endTime);
        _checkInvariants();
    }

    /// @notice Current CDT price a buyer would pay to settle `positionId`'s
    ///         blacklist auction. Decays from the lot's face value toward a
    ///         floor as the discount curve grows.
    /// @dev    THE FACE IS RE-READ LIVE, not served from the start snapshot —
    ///         this view calls {_effectiveFrozenFace}, exactly as
    ///         {settleBlacklistAuction} does, so the number quoted here is the
    ///         number the next block's settlement charges (the two differ only
    ///         by whatever moves in between, which is the same exposure every
    ///         Dutch quote carries).
    ///
    ///         WHAT THIS REPLACES: this doc used to say the face was a start
    ///         snapshot and tell buyers to "check the clone's live balances
    ///         before settling". That instruction was wrong twice over — the
    ///         clone's live balances INCLUDE the healthy custodied entries that
    ///         {Cdp.extractFrozenCollateral} evacuates out of the container
    ///         before handing it over, so reading them overstates the lot; and
    ///         they say nothing about the FROZEN/healthy classification, which
    ///         is what actually decides the lot. The lot is
    ///         `Cdp.quoteFrozenAuction(positionId)` and nothing else; a buyer
    ///         who wants the deliverable should read that.
    ///
    ///         THIS IS THE NUMBER TO PASS AS `maxPrice`. Read it, add whatever
    ///         slippage the caller is willing to accept for the blocks between
    ///         the read and the transaction landing, and hand that to
    ///         {settleBlacklistAuction}. Note the price DECAYS with time, so a
    ///         `maxPrice` read now is generous, never tight, on any later
    ///         block AT A FIXED FACE. The two events that can still raise the
    ///         charge above it are the two a buyer should want to re-quote
    ///         against: the lot GROWING (a further entry freezes, and the
    ///         charge follows it up — the buyer is charged for what they get),
    ///         and the oracle DEGRADING, which discards the live face and
    ///         falls back to the start snapshot. Both make settlement revert
    ///         with {BlacklistPriceAboveMax} rather than spend the allowance.
    ///
    ///         THIS VIEW REVERTS RATHER THAN SIGNALS when the lot cannot be
    ///         priced at all ({BlacklistLotUnpriceable}), because its whole
    ///         contract is "the number settlement charges", and in that state
    ///         settlement charges NOTHING — it reverts. Every sentinel
    ///         available is a lie the caller would act on: `0` is already
    ///         taken by the genuinely worthless lot that {NothingToAuction}
    ///         describes (re-conflating the two values that
    ///         `Cdp.quoteFrozenAuction`'s `fullyPriced` flag exists to keep
    ///         apart), and `type(uint256).max` would be read as a price by any
    ///         integrator that does not special-case it. A typed revert is
    ///         catchable — `try auction.blacklistAuctionPrice(...)` gives a
    ///         UI the exact state — and it matches what this view already does
    ///         for an unknown auction ({BlacklistAuctionNotFound}).
    function blacklistAuctionPrice(uint256 positionId) external view returns (uint256) {
        BlacklistAuction memory a = blacklistAuctions[positionId];
        if (!a.exists) revert BlacklistAuctionNotFound(positionId);
        a.frozenFaceValue = _effectiveFrozenFace(a);
        return _blacklistPrice(a);
    }

    /// @notice CHARGE FOR WHAT IS DELIVERED (owner ruling 2026-09-19). THE
    ///         PRICED SET IS THE DELIVERED SET, with no cap on either side.
    /// @dev    THE WHOLE RULE, in the order it is applied:
    ///
    ///           live quote fullyPriced           -> charge the DISCOUNTED LIVE
    ///                                               FACE of the lot actually
    ///                                               delivered
    ///           live degraded, snapshot trusted  -> charge off the snapshot
    ///                                               (the last trustworthy
    ///                                               number)
    ///           live degraded, snapshot degraded -> REVERT: we cannot price
    ///                                               what we are selling
    ///           always                           -> revert if the price
    ///                                               exceeds the buyer's
    ///                                               `maxPrice` (enforced in
    ///                                               {settleBlacklistAuction})
    ///
    ///         INVARIANT ENFORCED HERE: **whenever the delivered lot can be
    ///         valued at settlement, the winner pays the discounted oracle
    ///         face of the lot ACTUALLY DELIVERED — exactly, not merely at
    ///         most.** See {settleBlacklistAuction} for the full statement,
    ///         the one branch that qualifies it, and why this is the site.
    ///
    ///         `Cdp.quoteFrozenAuction` is the SAME function, over the SAME
    ///         `_isFrozenFor` predicate and the same live clone balances, that
    ///         `Cdp.extractFrozenCollateral` uses to decide what is evacuated
    ///         and what is removed. Calling it at settlement time therefore
    ///         prices exactly the set that is about to be delivered.
    ///
    ///         WHY THE `min(liveFace, snapshot)` CAP IS GONE. The cap existed
    ///         only because {settleBlacklistAuction} carried no `maxPrice`: a
    ///         face that GREW after the bid would have spent a buyer's standing
    ///         ERC20 allowance on terms they never agreed to, so the start
    ///         snapshot was used as a stand-in for consent the buyer had never
    ///         actually given. Settlement now takes that consent explicitly, so
    ///         the stand-in is redundant — and it was never free: it paid for
    ///         itself with a one-sided residual in which a lot that grew
    ///         mid-auction handed the extra entry to the buyer FOR NOTHING, out
    ///         of the borrower's collateral. The buyer is protected by their own
    ///         limit; the borrower's collateral does not leave for free. That
    ///         residual is CLOSED, not accepted — do not re-add the cap.
    ///
    ///         UNKNOWN IS NOT ZERO — WHY `fullyPriced` GATES THE LIVE NUMBER.
    ///         `Cdp._resolvePricesView` maps "cannot price this" to 0, and the
    ///         routes into that 0 are many (tripped circuit breaker, unsafe or
    ///         stale feed, missing route, reverting adapter, unset oracle), so
    ///         no single route can be fixed to make the number trustworthy.
    ///         Without the gate, a frozen entry whose feed degraded after the
    ///         auction opened would contribute NOTHING to `liveFace` and the
    ///         charge would fall — while the entry, still frozen, is still
    ///         delivered inside the container. The winner would get it free.
    ///         **A DEGRADED ORACLE MUST NEVER SILENTLY DISCOUNT THE CHARGE,
    ///         BECAUSE THE DELIVERED SET DOES NOT SHRINK WITH IT.** So when
    ///         `fullyPriced` is false the live number is DISCARDED, not floored
    ///         or blended.
    ///
    ///         AND THE SNAPSHOT IS ONLY A FALLBACK IF IT WAS ITSELF A
    ///         VALUATION. `startBlacklistAuction` stamps `startFullyPriced`
    ///         alongside the number. A snapshot taken while a feed was already
    ///         degraded is a LOWER BOUND, not a price; trusting it as a
    ///         fallback would make an auction opened during an outage cheap for
    ///         its whole seven-day window, and — under the old `min` — cheap
    ///         even AFTER the oracle recovered, because the understated
    ///         snapshot capped the healthy live face. Both halves of that are
    ///         gone: the live face is charged outright once it is trustworthy
    ///         again, and a degraded snapshot is never charged off at all.
    ///
    ///         WHEN NEITHER IS A VALUATION WE REFUSE, LOUDLY. There is no
    ///         honest number, and the alternatives are worse than waiting: the
    ///         live bound under-charges (the winner takes the unpriced entries
    ///         free), the degraded snapshot is the same understatement one
    ///         moment earlier, and `maxPrice` cannot rescue either — a buyer's
    ///         ceiling bounds an over-charge, never an under-charge, and the
    ///         party losing the under-charge is the BORROWER, who is not the
    ///         caller and consents to nothing here. The auction window is seven
    ///         days, so there is room for pricing to recover, and an expiry
    ///         routes the lot to the bad-debt cascade rather than stranding it.
    ///         Selling something we cannot price is worse than waiting.
    ///
    ///         "WORTH ZERO" IS NOT "CANNOT PRICE", AND THEY STAY APART. A lot
    ///         genuinely worth nothing returns `fullyPriced == true` with a
    ///         face of 0 — `Cdp.quoteFrozenAuction` `continue`s on a zero
    ///         DELIVERABLE AMOUNT before it ever looks at the price, so a
    ///         destroyed balance (Tether `destroyBlackFunds`) and a pooled
    ///         position with no clone never raise the flag. That lot leaves
    ///         here with 0 and is refused by {settleBlacklistAuction} with
    ///         {NothingToAuction}, which is the ZERO-FACE ESCAPE: the auction
    ///         stays open, expires, and routes to bad debt. An UNPRICEABLE lot
    ///         never reaches that check — it reverts here with
    ///         {BlacklistLotUnpriceable} instead. Two states, two errors, two
    ///         outcomes; never fold one into the other.
    function _effectiveFrozenFace(BlacklistAuction memory a) internal view returns (uint256) {
        (, uint256 liveFace,, bool fullyPriced) = cdpBlacklistExtraction.quoteFrozenAuction(a.sourcePositionId);
        // 1. The lot can be valued NOW: that value IS the charge. No cap.
        if (fullyPriced) return liveFace;
        // 2. It cannot, but the start snapshot was a real valuation: fall back
        //    to the last trustworthy number. An unpriceable lot is not a cheap
        //    lot, and the buyer's `maxPrice` is the consent that makes charging
        //    a number the chain cannot currently re-derive legitimate.
        if (a.startFullyPriced) return a.frozenFaceValue;
        // 3. Neither number is a valuation. Refuse to sell what we cannot
        //    price, and say so in a way nothing can mistake for a zero.
        revert BlacklistLotUnpriceable(a.sourcePositionId);
    }

    function _blacklistPrice(BlacklistAuction memory a) internal view returns (uint256) {
        uint256 d = _getDiscountRatio(a.auctionStartTime);
        return MembraneMath.mulRatio(
            a.frozenFaceValue, MembraneMath.DECIMAL_FRACTIONAL - d, MembraneMath.DECIMAL_FRACTIONAL
        );
    }

    /// @notice Buy the frozen lot: pay the discounted CDT price, which the CDP
    ///         uses to repay the position's debt (excess → original owner); the
    ///         custody clone is detached to the buyer, who claims directly from
    ///         it once the issuer un-freezes it.
    /// @dev    PRICED AT SETTLEMENT, NOT AT START (owner-approved 2026-09-19).
    ///         `frozenFaceValue` is stamped by {startBlacklistAuction} while
    ///         `Cdp.extractFrozenCollateral` recomputes the delivered lot from
    ///         `_isFrozenFor` HERE, at settlement. Between those two moments
    ///         anyone — most profitably the BORROWER, who keeps the entry and
    ///         still has the proceeds applied to their own debt — could shrink
    ///         the lot by clearing a stale `observedFrozen` through the
    ///         permissionless `Cdp.probeFrozen`, and this function — which took
    ///         only a `positionId`, with no minimum-received and (before
    ///         `maxPrice`) no maximum-paid either — would charge the full start
    ///         price for it and not revert.
    ///
    ///         {_effectiveFrozenFace} closes that: the charge is the lot's
    ///         value RIGHT NOW, whichever way it moved.
    ///
    ///         THE INVARIANT, STATED ACCURATELY (restated 2026-09-19 for the
    ///         charge-for-what-is-delivered rule). Two weaker forms preceded it
    ///         and both are retired. "**The winner can never pay for an entry
    ///         they do not receive**" was FALSE under the `min` cap, by
    ///         SUBSTITUTION — entry A (priced into the snapshot) unfreezes,
    ///         entry B freezes at equal-or-greater value, the live face does
    ///         not fall, `min` returns the snapshot, and the winner pays the
    ///         start price for a basket containing no A. "**Never pays MORE
    ///         than the discounted oracle face of the lot delivered**" was
    ///         true but one-sided: it permitted paying arbitrarily LESS, which
    ///         is exactly the residual the cap created. What the code now has
    ///         is an EQUALITY, in the branch that covers every priceable lot:
    ///
    ///           **WHENEVER THE DELIVERED LOT CAN BE VALUED AT SETTLEMENT, THE
    ///           WINNER PAYS THE DISCOUNTED ORACLE FACE OF THE LOT ACTUALLY
    ///           DELIVERED — EXACTLY, NOT MERELY AT MOST.**
    ///
    ///         True of this code because the charge is
    ///         `mulRatio(liveFace, 1 - d)` with NO cap on either side, and
    ///         `liveFace` is `Cdp.quoteFrozenAuction` — the same function, over
    ///         the same `_isFrozenFor` predicate and the same live clone
    ///         balances, that `Cdp.extractFrozenCollateral` uses two calls
    ///         later to decide what stays in the container. The priced set and
    ///         the delivered set are therefore the same set, read in the same
    ///         transaction (see ATOMICITY below). Exact to the `mulRatio`
    ///         floor, which is the shared rounding of every price in this
    ///         contract and is at most 1 wei of CDT, in the protocol's favour
    ///         never the buyer's. Both former counterexamples now satisfy it:
    ///         a SHRUNKEN lot is charged at its smaller live face, and a GROWN
    ///         one at its larger live face rather than handed over free.
    ///         Per-entry payment follows as a corollary in this branch — the
    ///         charge is derived from nothing but the delivered set, so no
    ///         entry outside it can contribute to the price.
    ///
    ///         THE ONE BRANCH THAT QUALIFIES IT is a lot that cannot be valued
    ///         live: when `quoteFrozenAuction` reports `fullyPriced == false`
    ///         there is no "oracle face of the lot delivered" to equal, and the
    ///         charge deliberately falls back to the start snapshot — but ONLY
    ///         if that snapshot was itself a valuation (`startFullyPriced`).
    ///         The equality degrades to the buyer's own bound there: the charge
    ///         never exceeds `maxPrice`, which is why that argument exists. If
    ///         the snapshot was ALSO taken while degraded there is no honest
    ///         number at all and settlement REVERTS {BlacklistLotUnpriceable}
    ///         rather than sell an unpriceable lot; the seven-day window is the
    ///         room to wait for pricing to recover, and expiry routes to the
    ///         bad-debt cascade if it does not.
    ///
    ///         THIS IS NOT THE ZERO-FACE ESCAPE. A lot the oracle values at
    ///         NOTHING is priceable — `fullyPriced` stays true — and is refused
    ///         below with {NothingToAuction} so the auction can expire into the
    ///         bad-debt cascade. A lot nobody can value reverts
    ///         {BlacklistLotUnpriceable} from {_effectiveFrozenFace}, one step
    ///         earlier. Different errors, different remedies; keep them apart.
    ///
    ///         BUYER CONSENT IS EXPLICIT (2026-09-19). `maxPrice` replaced an
    ///         inference: the old single-argument form treated the start
    ///         snapshot as a ceiling the buyer had agreed to, but the buyer
    ///         never saw it — they signed an ERC20 allowance, and the contract
    ///         spent whatever the curve happened to say at inclusion. A second
    ///         PARAMETER was chosen over an overload that kept the old
    ///         signature: this is a pre-launch protocol, so an ABI break is
    ///         acceptable, and an overload would have left the consent-free
    ///         entrypoint live — every integrator that did not opt in would
    ///         keep the defect, which is the definition of a SILENT break.
    ///         Changing the selector makes every stale caller fail loudly (a
    ///         compile error in-repo, a no-such-function revert on-chain)
    ///         instead of quietly settling at an unbounded price.
    ///
    ///         WHY HERE AND NOT IN THE CDP. The CDP cannot refund an
    ///         over-charge: `extractFrozenCollateral` routes the surplus above
    ///         the position's debt to `sendExcessTo`, which IS the position
    ///         owner — the very party with the incentive to shrink the lot. Any
    ///         "charge, then refund the difference" shape inside the CDP would
    ///         pay the attacker their own griefing profit. The only safe place
    ///         is before the CDT is pulled, which is here. Keeping it here also
    ///         leaves both organs' responsibilities where they already were:
    ///         `Cdp` owns the lot and quotes it, `Auction` owns the price and
    ///         the pull, and the fix adds NO new storage to either.
    ///
    ///         ATOMICITY: the quote and the delivery are read in the SAME
    ///         transaction, under `nonReentrant`, with only the CDT pull (a
    ///         protocol-owned Tokenfactory token, no hooks) in between, so
    ///         nothing can move the frozen set between the two reads.
    /// @param  positionId Position whose blacklist auction is being settled.
    /// @param  maxPrice   Highest CDT charge the caller accepts. Reverts
    ///                    {BlacklistPriceAboveMax} if the computed price
    ///                    exceeds it. Pass {blacklistAuctionPrice} plus the
    ///                    caller's own tolerance; pass `type(uint256).max` only
    ///                    to deliberately accept any price.
    function settleBlacklistAuction(uint256 positionId, uint256 maxPrice)
        external
        nonReentrant
        returns (uint256 price)
    {
        BlacklistAuction memory a = blacklistAuctions[positionId];
        if (!a.exists) revert BlacklistAuctionNotFound(positionId);
        if (block.timestamp > a.auctionEndTime) revert BlacklistAuctionExpired(positionId);

        // CHARGE FOR WHAT IS DELIVERED. The lot is re-valued HERE, on the state
        // as it stands now — see {_effectiveFrozenFace} for the full rule and
        // for the {BlacklistLotUnpriceable} refusal it can raise.
        a.frozenFaceValue = _effectiveFrozenFace(a);

        // ANTI-GIVEAWAY, ON THE NUMBER THAT IS ACTUALLY CHARGED. A zero-face
        // lot has nothing to deliver: it was opened only so the position can
        // expire into the bad-debt cascade (see the ZERO-FACE ESCAPE in
        // {startBlacklistAuction}). Settling it would price at 0 and hand the
        // custody clone away for free while the position keeps its residual
        // debt AND loses its collateral accounting — a strand, not a sale.
        //
        // THIS IS THE ONLY ZERO CHECK, and it deliberately runs AFTER the
        // re-valuation rather than on the raw start snapshot. Checking the
        // snapshot first was load-bearing only while the snapshot was a
        // ceiling; now that it is a degraded-oracle FALLBACK it is the wrong
        // number to refuse on, in both directions. A snapshot of 0 taken while
        // a feed was down would permanently refuse a lot that is worth real
        // money once the oracle recovers, and a positive snapshot never
        // rescues a lot that has since gone to 0. The live face is the number
        // the buyer pays and the number the borrower loses, so it is the
        // number the refusal has to be about.
        if (a.frozenFaceValue == 0) revert NothingToAuction(positionId);

        price = _blacklistPrice(a);
        // EXPLICIT CONSENT. Checked BEFORE any state is cleared and before any
        // CDT moves, so a refused price leaves the auction exactly as it was
        // and costs the caller nothing but gas.
        if (price > maxPrice) revert BlacklistPriceAboveMax(positionId, price, maxPrice);

        // CEI: clear auction state before external calls.
        delete blacklistAuctions[positionId];

        // Pull the CDT price from the buyer, let the CDP consume it during
        // extraction (it pulls `price` from this contract, burns the repaid
        // portion, and refunds any excess to `sendExcessTo`).
        if (price > 0) {
            Tokenfactory.pull(cdt, msg.sender, address(this), price);
            cdt.forceApprove(address(cdpBlacklistExtraction), price);
        }
        cdpBlacklistExtraction.extractFrozenCollateral(positionId, msg.sender, price, a.sendExcessTo);

        emit BlacklistAuctionSettled(positionId, msg.sender, price);
        _checkInvariants();
    }

    /// @notice Retire a blacklist auction whose collateral the issuer has
    ///         un-frozen — the position can now resolve it normally. (An
    ///         engine-observed freeze clears when a real outbound transfer of
    ///         the denom succeeds again — see the CDP's withdraw path.)
    function cancelBlacklistAuction(uint256 positionId) external nonReentrant {
        if (!blacklistAuctions[positionId].exists) revert BlacklistAuctionNotFound(positionId);
        if (cdpBlacklistExtraction.isPositionCollateralFrozen(positionId)) revert CloneStillFrozen(positionId);
        delete blacklistAuctions[positionId];
        emit BlacklistAuctionCancelled(positionId);
    }

    /// @notice Conclude an EXPIRED, unsold blacklist auction: route the
    ///         position into the bad-debt cycle and hand the unsold clone to
    ///         the protocol. Permissionless once the auction window has passed.
    function concludeUnsoldBlacklistAuction(uint256 positionId) external nonReentrant {
        BlacklistAuction memory a = blacklistAuctions[positionId];
        if (!a.exists) revert BlacklistAuctionNotFound(positionId);
        if (block.timestamp <= a.auctionEndTime) revert BlacklistAuctionStillLive(positionId);

        delete blacklistAuctions[positionId];
        cdpBlacklistExtraction.routeFrozenToBadDebt(positionId);
        emit BlacklistAuctionConcludedUnsold(positionId);
    }

    /// @notice DEPRECATED (Phase O Stream 3.D) — circuit-breaker callable
    ///         only while the proceeds router is unset.
    /// @dev    REMEDIATION (AUC-D-01): the previous unconditional escape
    ///         hatch was the bug — owners could pocket `swapForFee`
    ///         proceeds. Now it reverts whenever a router is wired,
    ///         forcing the canonical four-way split path.
    ///
    ///         DEPRECATION NOTE: in the post-Phase-O init-pattern world,
    ///         `revenueRouter` is wired by `initialize` at deployment,
    ///         so this function CAN NEVER SUCCEED on a live deployment.
    ///         It is retained as a no-op-on-success / always-revert
    ///         escape hatch for the test-graph "legacy hold mode"
    ///         deployments only. After owner-renouncement the function
    ///         is also `NotOwner`-blocked. NO CODE CHANGE; this comment
    ///         flags the function as deprecated for future redeploys
    ///         that drop it entirely.
    function sweepCdtTo(address to, uint256 amount) external onlyOwner nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        if (address(revenueRouter) != address(0)) revert RouterAlreadyWired();
        cdt.safeTransfer(to, amount);
        emit CdtSwept(to, amount);
        _checkInvariants();
    }

    /// @notice AUC-D-01 completion — forward every per-denom proceed held during
    ///         legacy mode to the now-wired router, using the same pattern as
    ///         `swapForFee` STEP 5 (safeTransfer CDT, then recordRevenue), and
    ///         clear the trackers.
    /// @dev    Requires this Auction to be an authorised RevDist revenue source
    ///         (`setRevenueSource(auction, true)`) when held proceeds exist; in
    ///         the normal deploy (router wired before any swap) `_heldDenoms` is
    ///         empty and this is a no-op.
    function _sweepHeldProceedsToRouter(IRevDistRevenueRouter router) internal {
        uint256 n = _heldDenoms.length;
        for (uint256 i = 0; i < n; ++i) {
            bytes32 d = _heldDenoms[i];
            uint256 amt = heldProceeds[d];
            if (amt > 0) {
                heldProceeds[d] = 0;
                cdt.safeTransfer(address(router), amt);
                router.recordRevenue(d, amt);
                emit ProceedsForwardedToRevDist(d, address(router), amt);
            }
        }
        delete _heldDenoms;
    }

    /// @inheritdoc MembraneAccessControl
    function _applyConfigChange(bytes32 fieldId, bytes memory newValue) internal override {
        if (fieldId == bytes32("auction.initial_discount")) {
            uint256 v = abi.decode(newValue, (uint256));
            if (v < MIN_DISCOUNT_PCT || v > MAX_DISCOUNT_PCT) {
                revert DiscountOutOfRange(v, MIN_DISCOUNT_PCT, MAX_DISCOUNT_PCT);
            }
            config.initialDiscount = v;
        } else if (fieldId == bytes32("auction.discount_increase")) {
            uint256 v = abi.decode(newValue, (uint256));
            if (v < MIN_DISCOUNT_INCREASE || v > MAX_DISCOUNT_INCREASE) {
                revert DiscountOutOfRange(v, MIN_DISCOUNT_INCREASE, MAX_DISCOUNT_INCREASE);
            }
            config.discountIncrease = v;
        } else if (fieldId == bytes32("auction.timeframe_s")) {
            uint256 v = abi.decode(newValue, (uint256));
            if (v < MIN_TIMEFRAME_S || v > MAX_TIMEFRAME_S) {
                revert TimeframeOutOfRange(v, MIN_TIMEFRAME_S, MAX_TIMEFRAME_S);
            }
            config.discountIncreaseTimeframeS = v;
        } else if (fieldId == bytes32("auction.twap_timeframe_m")) {
            uint256 v = abi.decode(newValue, (uint256));
            if (v < MIN_TWAP_TIMEFRAME_M || v > MAX_TWAP_TIMEFRAME_M) {
                revert TwapOutOfRange(v, MIN_TWAP_TIMEFRAME_M, MAX_TWAP_TIMEFRAME_M);
            }
            config.twapTimeframeM = v;
        } else if (fieldId == bytes32("auction.delay_window_m")) {
            config.delayWindowM = abi.decode(newValue, (uint256));
        } else if (fieldId == bytes32("auction.send_to_stakers")) {
            config.sendToStakers = abi.decode(newValue, (bool));
        } else if (fieldId == bytes32("auction.positions_contract")) {
            config.positionsContract = abi.decode(newValue, (address));
        } else if (fieldId == bytes32("auction.staking_contract")) {
            config.stakingContract = abi.decode(newValue, (address));
        } else {
            revert UnknownConfigField(fieldId);
        }
        _checkInvariants();
    }

    // -----------------------------------------------------------------
    // Views
    // -----------------------------------------------------------------

    /// @notice qnt:121-131 — discount ratio at `now` for an auction started
    ///         at `auctionStart`.
    function getDiscountRatio(uint64 auctionStart) external view returns (uint256) {
        return _getDiscountRatio(auctionStart);
    }

    /// @notice Read-only getter for an active per-asset allocation.
    function getAllocation(bytes32 asset) external view returns (AssetBadDebtAllocation memory) {
        return saleAlloc[asset];
    }

    function isAllocationActive(bytes32 asset) external view returns (bool) {
        return saleAssetActive[asset];
    }

    function saleAssetCount() external view returns (uint256) {
        return _activeAssetCount();
    }

    /// @notice Length of the underlying assets array (includes inactive
    ///         entries). Use `saleAssetCount` for the active-only count.
    function saleAssetsLength() external view returns (uint256) {
        return saleAssets.length;
    }

    function saleAssetAt(uint256 i) external view returns (bytes32) {
        return saleAssets[i];
    }

    // -----------------------------------------------------------------
    // Internal helpers
    // -----------------------------------------------------------------

    function _validateConfig(Config memory cfg) internal pure {
        if (cfg.initialDiscount < MIN_DISCOUNT_PCT || cfg.initialDiscount > MAX_DISCOUNT_PCT) {
            revert DiscountOutOfRange(cfg.initialDiscount, MIN_DISCOUNT_PCT, MAX_DISCOUNT_PCT);
        }
        if (cfg.discountIncrease < MIN_DISCOUNT_INCREASE || cfg.discountIncrease > MAX_DISCOUNT_INCREASE) {
            revert DiscountOutOfRange(cfg.discountIncrease, MIN_DISCOUNT_INCREASE, MAX_DISCOUNT_INCREASE);
        }
        if (cfg.discountIncreaseTimeframeS < MIN_TIMEFRAME_S || cfg.discountIncreaseTimeframeS > MAX_TIMEFRAME_S) {
            revert TimeframeOutOfRange(cfg.discountIncreaseTimeframeS, MIN_TIMEFRAME_S, MAX_TIMEFRAME_S);
        }
        if (cfg.twapTimeframeM < MIN_TWAP_TIMEFRAME_M || cfg.twapTimeframeM > MAX_TWAP_TIMEFRAME_M) {
            revert TwapOutOfRange(cfg.twapTimeframeM, MIN_TWAP_TIMEFRAME_M, MAX_TWAP_TIMEFRAME_M);
        }
    }

    /// @dev qnt:121-131 — `total = initial + increase * ticks`, capped at 99%.
    ///      A-D-11 (DONE): the delay window is skipped (0) when the contract's
    ///      desired asset is MBRN, the configured delay otherwise — matching Rust
    ///      `auction/src/contracts.rs:455` (`config.desired_asset == config.mbrn_denom`).
    function _getDiscountRatio(uint64 auctionStart) internal view returns (uint256) {
        uint256 delayS = (config.desiredAsset == config.mbrnDenom) ? 0 : config.delayWindowM * 60;
        uint256 nowTs = block.timestamp;
        if (nowTs <= uint256(auctionStart) + delayS) {
            return config.initialDiscount;
        }
        uint256 timePostDelay;
        unchecked {
            timePostDelay = nowTs - uint256(auctionStart) - delayS;
        }
        uint256 ticks = timePostDelay / config.discountIncreaseTimeframeS;
        uint256 total = config.initialDiscount + config.discountIncrease * ticks;
        if (total > DISCOUNT_CAP) return DISCOUNT_CAP;
        return total;
    }

    /// @dev qnt:378 — first active allocation (`cdt_fulfilled < cdt_bad_debt
    ///      && mbrn_used < mbrn_allocated`). Returns bytes32(0) if none.
    function _firstActiveAsset() internal view returns (bytes32) {
        uint256 len = saleAssets.length;
        for (uint256 i = 0; i < len; ++i) {
            bytes32 a = saleAssets[i];
            if (!saleAssetActive[a]) continue;
            AssetBadDebtAllocation storage alloc = saleAlloc[a];
            if (alloc.cdtFulfilled < alloc.cdtBadDebt && alloc.mbrnUsed < alloc.mbrnAllocated) {
                return a;
            }
        }
        return bytes32(0);
    }

    function _activeAssetCount() internal view returns (uint256 n) {
        uint256 len = saleAssets.length;
        for (uint256 i = 0; i < len; ++i) {
            if (saleAssetActive[saleAssets[i]]) ++n;
        }
    }

    /// @dev Removes the asset's allocation, fires shortfall callback, and
    ///      clears the singleton sale if no allocations remain.
    function _terminateAsset(bytes32 asset, uint256 mbrnAllocated, uint256 mbrnUsed, uint256 cdtFulfilled) internal {
        // BAD_DEBT_WATERFALL §2.3 — shortfall flows back to CDP only on case
        // (a): MBRN exhausted but CDT not covered.
        uint256 reservedCdt = saleAlloc[asset].cdtBadDebt;
        uint256 shortfall = mbrnUsed >= mbrnAllocated && cdtFulfilled < reservedCdt ? reservedCdt - cdtFulfilled : 0;

        delete saleAlloc[asset];
        saleAssetActive[asset] = false;

        emit MBRNSaleTerminated(asset, reservedCdt, cdtFulfilled, shortfall);

        if (shortfall > 0 && address(cdpShortfallHandler) != address(0)) {
            cdpShortfallHandler.handleAuctionShortfall(asset, shortfall);
        }

        if (_activeAssetCount() == 0) {
            _clearMBRNSale();
        }
    }

    /// @dev Wipe the singleton sale. REMEDIATION (AUC-M-01 / A-D-04): for
    ///      every still-active per-asset allocation we now lift its Disco
    ///      freeze (passing the allocation's `cdtFulfilled` so Disco can
    ///      compute its shortfall) BEFORE deleting the allocation. Without
    ///      this, every removed asset would be permanently frozen on the
    ///      Disco side.
    ///      WHY (try/catch): admin's force-wipe is the priority — a
    ///      misconfigured Disco mustn't be able to block the wipe.
    /// @dev Post-op runtime invariant guard. Cheap predicates only.
    ///      Called as the LAST line of every state-changing external.
    function _checkInvariants() private view {
        AuctionInvariants.Config memory c = AuctionInvariants.Config({
            owner: owner,
            governance: governance,
            initial_discount: config.initialDiscount,
            discount_increase: config.discountIncrease,
            timeframe: config.discountIncreaseTimeframeS,
            twap_period: config.twapTimeframeM
        });

        if (!AuctionInvariants.inv_discount_initial_bounded(c)) {
            revert InvariantViolation_inv_discount_initial_bounded();
        }
        if (!AuctionInvariants.inv_discount_increase_bounded(c)) {
            revert InvariantViolation_inv_discount_increase_bounded();
        }
        if (!AuctionInvariants.inv_timeframe_bounded(c)) {
            revert InvariantViolation_inv_timeframe_bounded();
        }
        if (!AuctionInvariants.inv_twap_bounded(c)) {
            revert InvariantViolation_inv_twap_bounded();
        }
        if (!AuctionInvariants.inv_owner_governance_distinct(c)) {
            revert InvariantViolation_inv_owner_governance_distinct();
        }

        // inv_no_cdt_in_fee_auctions: cheap (1 SLOAD of the per-denom
        // exists flag). startAuction rejects denom==cdt at write site;
        // this is the post-op witness.
        bool cdtPresent = feeAuctions[config.cdtDenom].exists;
        if (!AuctionInvariants.inv_no_cdt_in_fee_auctions(cdtPresent)) {
            revert InvariantViolation_inv_no_cdt_in_fee_auctions();
        }

        // Composite predicate ties the above together (qnt:449-454).
        if (!AuctionInvariants.inv_no_unilateral_capital_loss_path_AU(c)) {
            revert InvariantViolation_inv_no_unilateral_capital_loss_path_AU();
        }

        // inv_mbrn_sale_summed_consistent: cheap (3 SLOADs — active flag,
        // cdtFulfilled, maxCdt). The per-allocation predicate
        // (inv_mbrn_sale_allocations_consistent) iterates `saleAssets` and
        // is `ghost` — skipped per PHASE-N1 budget.
        if (mbrnSaleActive) {
            if (mbrnSale.cdtFulfilled > mbrnSale.maxCdt) {
                revert InvariantViolation_inv_mbrn_sale_summed_consistent();
            }
        }
        // NOTE: inv_mbrn_sale_allocations_consistent (per-allocation) is
        // ghost (iterates saleAssets) — skipped per PHASE-N1 budget. The
        // per-fill arithmetic in `_buy` and `fulfillBadDebt` already
        // enforces `mbrn_used <= mbrn_allocated` (defense-in-depth at
        // `MbrnUsedAboveAllocation`) and `cdt_fulfilled <= cdt_bad_debt`
        // (the `applied = min(sentCdt, outstanding)` clamp).
    }

    function _clearMBRNSale() internal {
        if (!mbrnSaleActive) return;
        ILtvDiscoMbrnSink sink = ltvDiscoSink;
        uint256 len = saleAssets.length;
        for (uint256 i = 0; i < len; ++i) {
            bytes32 a = saleAssets[i];
            if (saleAssetActive[a]) {
                // [STEP X1: snapshot `cdtFulfilled` BEFORE deletion so the
                //           sink call gets a faithful shortfall computation.]
                uint256 cdtFulfilledLocal = saleAlloc[a].cdtFulfilled;
                delete saleAlloc[a];
                saleAssetActive[a] = false;
                // [STEP X2: notify Disco — order matters: state delete first
                //           (CEI), then external. The sink's
                //           `clearBadDebtFreeze` is the only path that lifts
                //           the per-asset freeze.]
                if (address(sink) != address(0)) {
                    try sink.clearBadDebtFreeze(a, cdtFulfilledLocal) {
                        // ok
                    } catch {
                        // swallow — admin's force-wipe priority over a
                        // misbehaving sink.
                    }
                }
            }
        }
        delete saleAssets;
        delete mbrnSale;
        mbrnSaleActive = false;
        emit MBRNSaleCleared();
    }
}
