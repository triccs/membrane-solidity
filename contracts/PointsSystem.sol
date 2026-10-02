// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {MembraneMath} from "./lib/Math.sol";
import {Tokenfactory} from "./lib/Tokenfactory.sol";

/// @title  IPointsAwardable
/// @notice Weight-accrual hooks consumed by LtvDisco. Each call reports a
///         CDT-denominated dollar value that becomes pro-rata claim weight
///         on the current epoch's fixed MBRN emission — points are never a
///         balance, only a share of a bounded pie.
/// @dev    Successor to the Quint `Give*` actions
///         (`specs/quint/shared/points_system.qnt:386-498`). The Rust
///         SubMsg/reply pattern stays flattened into direct calls. The old
///         `awardManagementPoints` / `awardActionPoints` entries are
///         DELETED (owner rulings 2026-08-19): the flat management bonus is
///         superseded by value-moved borrower weighting via `onDebtAction`,
///         and no action source ever called `awardActionPoints`.
interface IPointsAwardable {
    /// @notice Depositor revenue paid in LtvDisco — accrues Lender-class
    ///         weight equal to the CDT revenue value. (LtvDisco only.)
    function awardLenderRevenue(address lender, uint256 dollarValue) external;

    /// @notice Affiliate fee — accrues weight equal to the fee value, in
    ///         the CLASS of the actor whose activity generated it (owner
    ///         ruling 2026-08-19: "affiliates should earn fees in the same
    ///         vein that managers do, by fee, but in the class that their
    ///         affiliate is earning said fee in"). LtvDisco passes Lender
    ///         (the fee comes out of a depositor's revenue claim); a
    ///         borrower-side affiliate payment would pass Borrower.
    function awardAffiliateFee(address affiliate, uint256 dollarValue, PointsSystem.Class class_)
        external;

    /// @notice Curator fee settled by a listed aligned vault — accrues
    ///         RiskManager-class weight for the fee's dollar value, shaped
    ///         by the L1 skin multiplier and the L3 realized-loss discount
    ///         (docs/CURATOR-INCENTIVE-ALIGNMENT.md §L1/§L3). Auth:
    ///         requires both `curatorRegistry.isListed(msg.sender)` and the
    ///         primary-factory-derived `incentivesEnabled(msg.sender)` bit.
    /// @param  curator      the risk-management actor being credited
    /// @param  dollarValue  full pre-sacrifice fee value (1e18 ≈ $1)
    /// @param  skinRatioWad curator skin ÷ managed TVL (WAD), measured from
    ///                      the time-weighted value of the curator's own vault
    ///                      shares. Permissionless registry bonds are excluded
    ///                      because their economic owner is not attributable
    ///                      to the curator. Below
    ///                      `OWNER_TBD_SKIN_FLOOR_WAD` the award is ZERO
    ///                      (L1 floor-to-earn); the caller (audited
    ///                      template) measures it.
    /// @param  gainRatioWad the epoch's realized gain ÷ managed TVL (WAD),
    ///                      applied as L3 loss-score earn-back before the
    ///                      discount is read.
    function awardCuratorFee(
        address curator,
        uint256 dollarValue,
        uint256 skinRatioWad,
        uint256 gainRatioWad
    ) external;

    /// @notice Realized-loss report from a listed aligned vault (L2 + L3).
    ///         FORFEITS the curator's unvested RiskManager weight for every
    ///         epoch still inside the vesting window at report time (coarse,
    ///         curator-keyed) AND feeds the L3 decaying loss score. Auth: a
    ///         incentive-enabled listed vault (the settle-loss path) OR the
    ///         `curatorRegistry` itself (the legacy engine-only slash
    ///         compatibility path; the current share route does not invoke it).
    ///         S3 WIRED (2026-08-27): per the
    ///         caller (`AlignedVaultBase._handleRealizedLoss`) ALSO calls
    ///         `CuratorRegistry.slashOnLoss(vault, lossRatio)` in the same tx,
    ///         so the registry bond remains an independent loss backstop.
    /// @param  curator      the risk-management actor whose loss is reported
    /// @param  lossRatioWad realized principal loss ÷ managed TVL (WAD);
    ///                      may be 0 for a pure forfeiture (e.g. a slash
    ///                      signal) — the forfeiture marker is set either way
    function reportCuratorLoss(address curator, uint256 lossRatioWad) external;

    /// @notice Fee-sacrifice election for (user, class): the fraction of
    ///         their fees the user gives up for `(1 + ratio)x` points.
    ///         Payers read this at the fee-transfer moment and redirect
    ///         the sacrificed share into their own yield pool; the points
    ///         multiplier is applied internally on award, so callers keep
    ///         passing the FULL pre-sacrifice dollar value.
    function sacrificeRatioWad(address user, PointsSystem.Class class_)
        external
        view
        returns (uint256);
}

/// @notice CDP-side hook. Called on every repay/increaseDebt AFTER interest
///         accrual and BEFORE the transaction's own debt mutation — the
///         Rust insertion point (`positions.rs:701`, `:1483`), which is
///         load-bearing: snapshotting pre-action debt is what makes
///         "borrow into the window, repay, exit" net to zero weight.
interface IPointsDebtSource {
    function onDebtAction(
        uint256 positionId,
        address positionOwner,
        uint256 totalDebt,
        bytes32[] calldata denoms
    ) external;
}

/// @notice Volatility predicate + opportunistic crank, implemented by
///         `VolatilityTracker`.
interface IVolWindowSource {
    function anyVolatile(bytes32[] calldata assets) external view returns (bool);
    function observeMany(bytes32[] calldata assets) external returns (uint256);
}

/// @notice Listing and factory-derived incentive-eligibility checks on the
///         curator registry. Canonical CuratorVault listing and activation are
///         permissionless; pooled families remain outside this model.
interface ICuratorRegistryIsListed {
    function isListed(address vault) external view returns (bool);
    function incentivesEnabled(address vault) external view returns (bool);
}

/// @notice Read surface of the CDP consumed by the permissionless
///         `settleWindow` poke (mirrors Rust `CheckManagementPoints`,
///         `points-system/src/contracts.rs:2115-2187`, which queried the
///         CDP for collateral + window state).
interface ICdpPositionReader {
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
        );

    function positionDebt(uint256 positionId) external view returns (uint256);

    function positionCollateral(uint256 positionId, address positionOwner)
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
        );
}

/// @title  PointsSystem
/// @notice Epoch-budgeted MBRN emissions, split in thirds across three
///         actor classes and distributed pro-rata by dollar value moved.
///
///         Source-of-truth ports and rulings:
///         - Rust:  `contracts/points-system/src/contracts.rs` (award flows)
///         - Rust:  `contracts/cdp/src/positions.rs:3895-3934` (the
///                  volatility-window debt-delta state machine, moved here
///                  from CDP state per owner ruling 2026-08-19: "CDP doesn't
///                  have to take the snapshot, the points system will")
///         - Owner ruling: 100,000 MBRN per month, thirds across
///                  borrower / lender / risk-manager, weight = value moved.
///         - Owner ruling: all owner-gated surface DELETED. This contract
///                  has no owner, no governance, no tunables — constants
///                  and immutables only, plus a deployer-gated one-shot
///                  `initialize` for launch wiring.
///
///         The pie IS the cap
///         ------------------
///         The Rust `total_mbrn_distribution <= max` check the old port
///         dropped is not reinstated — it is superseded. `claim` pays
///         `CLASS_BUDGET * userWeight / classWeight` for CLOSED epochs
///         only, so the sum of all claims in one (epoch, class) can never
///         exceed CLASS_BUDGET: the formula is the supply cap. Unclaimed
///         rounding dust and zero-activity epochs simply never mint.
///
///         Borrower class — the volatility-window flow
///         -------------------------------------------
///         PARITY with Rust `check_volatile_window_and_update`:
///         - A position ENTERS the window when any of its collateral
///           assets is volatile (tracker predicate) and no snapshot is
///           active; its pre-action total debt is snapshotted
///           (`vol_window_initial_debt`, positions.rs:3906-3908).
///         - On EXIT (no asset volatile) the snapshot is cleared
///           unconditionally and weight accrues iff debt ended LOWER:
///           a strict two-point `initial > current` comparison
///           (positions.rs:3917-3918). Per owner ruling there is NO
///           intra-window high-water-mark and no repay-timing requirement:
///           "as long as the debt ends lower."
///         - DIVERGENCE from Rust: the award is not the flat 5-point
///           `MANAGEMENT_POINTS_REWARD` (contracts.rs:2073) but the debt
///           retired, `initial - current` (owner: "all the points should
///           be weighted on the value moved"). Under a fixed pie the flat
///           award was multi-position sybil bait; value-moved makes
///           splitting positions weight-neutral.
///         - The award lands retroactively at window exit: on the next
///           CDP debt action that runs the hook, or via the permissionless
///           `settleWindow` poke (Rust `CheckManagementPoints`).
contract PointsSystem is ReentrancyGuard, IPointsAwardable, IPointsDebtSource {
    // -----------------------------------------------------------------
    // Constants
    // -----------------------------------------------------------------

    /// @notice Fixed MBRN emitted per epoch. Owner ruling: 100,000 MBRN
    ///         per month, a named constant defaulted to for now (NOT
    ///         governance-tunable yet, deliberately).
    uint256 public constant EMISSIONS_PER_EPOCH = 100_000e18;

    /// @notice Epoch length. "Per month" per the ruling.
    uint256 public constant EPOCH_DURATION_S = 30 days;

    /// @notice Per-class emission per epoch — the thirds split. The 1-wei
    ///         division dust (3 * CLASS_BUDGET < EMISSIONS_PER_EPOCH) is
    ///         never minted.
    uint256 public constant CLASS_BUDGET = EMISSIONS_PER_EPOCH / 3;

    // -----------------------------------------------------------------
    // Actor classes
    // -----------------------------------------------------------------

    /// @notice The three emission classes (owner ruling). RiskManager accrues
    ///         via `awardCuratorFee` (listed curator vaults) plus any
    ///         RiskManager-class affiliate legs — the LtvDisco per-deposit
    ///         manager fee that once fed this class is DELETED (§6 RULED
    ///         2026-08-23; management moves to wrapper-vault families).
    enum Class {
        Borrower,
        Lender,
        RiskManager
    }

    // -----------------------------------------------------------------
    // Immutables + one-shot wiring
    // -----------------------------------------------------------------

    /// @notice The MBRN token. This contract must hold MINTER_ROLE on it
    ///         (granted at deploy); emissions are lazily minted on claim,
    ///         never pre-funded.
    IERC20 public immutable mbrn;

    /// @notice Epoch 0 starts at deploy.
    uint64 public immutable epochZero;

    /// @notice Deployer, only ever used to gate the one-shot `initialize`.
    ///         No ongoing authority exists after wiring.
    address public immutable deployer;

    /// @notice CDP — sole authorized caller of `onDebtAction`, and the read
    ///         surface for `settleWindow`. One-shot wired.
    address public cdp;

    /// @notice LtvDisco — authorized caller of the two award hooks
    ///         (alongside `transmuter`). One-shot wired.
    address public ltvDisco;

    /// @notice Transmuter — authorized caller of `awardLenderRevenue` and
    ///         `awardAffiliateFee`. It reports realized tranche share-price
    ///         appreciation as Lender-class weight for depositors and their
    ///         registered affiliates (POINTS ONLY — the Transmuter moves no
    ///         funds for this). One-shot wired.
    address public transmuter;

    /// @notice Volatility predicate source. One-shot wired.
    IVolWindowSource public volTracker;

    /// @notice Curator registry — auth root for `awardCuratorFee`
    ///         (any LISTED vault may report its curator's settled fee).
    ///         One-shot wired.
    ICuratorRegistryIsListed public curatorRegistry;

    // -----------------------------------------------------------------
    // State — epoch weight ledger
    // -----------------------------------------------------------------

    /// @notice Total weight accrued per (epoch, class). CDT-value units
    ///         (1e18 ≈ $1); commensurable across all three classes with
    ///         zero oracle calls since every feeder is CDT-denominated.
    mapping(uint256 epoch => mapping(Class => uint256)) public classWeight;

    /// @notice Per-user weight per (epoch, class). Zeroed on claim.
    mapping(uint256 epoch => mapping(Class => mapping(address user => uint256))) public
        userWeight;

    /// @notice MBRN minted so far per (epoch, class). Bookkeeping for the
    ///         `claimed <= CLASS_BUDGET` invariant; the claim formula
    ///         enforces the bound structurally.
    mapping(uint256 epoch => mapping(Class => uint256)) public classClaimed;

    // -----------------------------------------------------------------
    // State — borrower volatility-window snapshots
    // -----------------------------------------------------------------

    /// @notice Rust `Position.vol_window_initial_debt: Option<Uint128>`
    ///         moved out of CDP state (owner ruling). `active` is the
    ///         Option discriminant — debt can legitimately be 0.
    struct WindowSnap {
        uint128 initialDebt;
        bool active;
    }

    /// @notice Per-position window snapshot.
    mapping(uint256 positionId => WindowSnap) public windowSnap;

    // -----------------------------------------------------------------
    // State — fee-sacrifice elections
    // -----------------------------------------------------------------

    /// @notice Fee-sacrifice election, per (user, class): give up
    ///         `ratio` of your fees in that class to earn `(1 + ratio)x`
    ///         points on them (owner design 2026-08-20 — r=1e18 ⇒ 2x,
    ///         r=5e17 ⇒ 1.5x). The forgone fees stay behind and boost
    ///         other participants' yield at each payer's own pool.
    ///
    ///         SELF-SERVICE AND UNGATED, deliberately: every payer reads
    ///         this ratio in the SAME transaction that both moves the fee
    ///         and awards the points, so the boost can never be collected
    ///         without the fee actually being given up in that same call —
    ///         toggling is self-consistent at every instant.
    ///
    ///         Scope: fee-backed awards only (`awardLenderRevenue`,
    ///         `awardAffiliateFee`, `awardCuratorFee`). The Borrower
    ///         volatility-window path is
    ///         NOT multiplied — borrowers earn no fees, so a sacrifice
    ///         there would be a free boost.
    mapping(address user => mapping(Class => uint256)) public sacrificeRatioWad;

    // -----------------------------------------------------------------
    // Constants — sacrifice bounds
    // -----------------------------------------------------------------

    /// @notice WAD unit for sacrifice ratios (1e18 == give up 100%).
    uint256 public constant SACRIFICE_WAD = 1e18;

    // -----------------------------------------------------------------
    // Constants — curator alignment (L1/L2/L3), ALL OWNER-TBD
    // -----------------------------------------------------------------
    //
    // docs/CURATOR-INCENTIVE-ALIGNMENT.md §5 — the owner has NOT ruled
    // these numbers ("build with clearly marked placeholder constants and
    // ask before launch"). Every OWNER_TBD_* constant below is a PROPOSED
    // value awaiting the owner's ruling:
    //
    //   OWNER_TBD_VESTING_EPOCHS     = 3     L2: RiskManager claims vest
    //                                        K epochs (~90d); forfeiture
    //                                        window is the same K.
    //   OWNER_TBD_SKIN_FLOOR_WAD     = 1e16  L1: 1% skin floor-to-earn;
    //                                        below it the fee still pays
    //                                        but RiskManager weight is 0.
    //   OWNER_TBD_SKIN_TARGET_WAD    = 1e17  L1: 10% skin saturates the
    //                                        sqrt multiplier.
    //   OWNER_TBD_SKIN_MULT_CAP_WAD  = 2e18  L1: 2x multiplier cap.
    //   OWNER_TBD_DISCOUNT_CAP_WAD   = 75e16 L3: discount never exceeds
    //                                        75% (0.25x floor — the
    //                                        anti-underwater-gambling
    //                                        guard).
    //   OWNER_TBD_LOSS_DECAY_WAD     = 5e17  L3: 50% loss-score decay per
    //                                        clean epoch (~full recovery
    //                                        in 3-4 clean epochs).
    //   OWNER_TBD_LOSS_SLOPE_WAD     = 5e18  L3: 5x slope — 1% realized
    //                                        loss ⇒ 5% discount; with the
    //                                        cap, 15% loss saturates.

    /// @notice L2 vesting window: `claim(epoch, RiskManager)` requires
    ///         `currentEpoch >= epoch + K`. OWNER-TBD placeholder.
    uint256 public constant OWNER_TBD_VESTING_EPOCHS = 3;

    /// @notice L1 skin floor-to-earn (WAD ratio of managed TVL). Below it
    ///         the skin multiplier is 0 — no RiskManager weight at all.
    ///         OWNER-TBD placeholder.
    uint256 public constant OWNER_TBD_SKIN_FLOOR_WAD = 1e16;

    /// @notice L1 skin ratio at which the sqrt multiplier saturates.
    ///         OWNER-TBD placeholder.
    uint256 public constant OWNER_TBD_SKIN_TARGET_WAD = 1e17;

    /// @notice L1 multiplier cap (WAD; 2e18 == 2x). OWNER-TBD placeholder.
    uint256 public constant OWNER_TBD_SKIN_MULT_CAP_WAD = 2e18;

    /// @notice L3 discount cap (WAD; 75e16 == max 75% discount).
    ///         OWNER-TBD placeholder.
    uint256 public constant OWNER_TBD_DISCOUNT_CAP_WAD = 75e16;

    /// @notice L3 per-epoch loss-score decay (WAD; 5e17 == score halves
    ///         each clean epoch). OWNER-TBD placeholder.
    uint256 public constant OWNER_TBD_LOSS_DECAY_WAD = 5e17;

    /// @notice L3 discount slope (WAD multiplier on the loss score).
    ///         OWNER-TBD placeholder.
    uint256 public constant OWNER_TBD_LOSS_SLOPE_WAD = 5e18;

    /// @notice Cap on lazy loss-decay iterations. With any DECAY >= ~20%
    ///         the residual after 32 applications is below every economic
    ///         threshold (0.5^32 ≈ 2.3e-10 of the score at the proposed
    ///         50%), so longer clean gaps apply exactly 32 steps instead
    ///         of looping unboundedly. NOT owner-tunable — a numerical
    ///         bound, not a policy knob.
    uint256 public constant LOSS_DECAY_MAX_ITER = 32;

    // -----------------------------------------------------------------
    // State — curator alignment (L2 forfeiture + L3 loss score)
    // -----------------------------------------------------------------

    /// @notice L2 forfeiture marker: the epoch of the curator's most
    ///         recent loss report. `claim(epoch, RiskManager)` reverts
    ///         while the marker falls in `[epoch, epoch + K]` — coarse
    ///         and CURATOR-KEYED (doc §L2: one bad vault forfeits the
    ///         operator's whole class accrual for the window; the
    ///         coarseness is a feature, it prices operating a bad vault
    ///         against everything else the curator does).
    ///
    ///         The single marker alone cannot make OLD forfeitures
    ///         permanent (a later report overwrites it), so
    ///         `reportCuratorLoss` ALSO eagerly zeroes the killed epochs'
    ///         `userWeight` — a bounded K+1 loop. The live marker then
    ///         only needs to cover weight accrued to the report epoch
    ///         AFTER the report landed. Forfeited weight is never
    ///         claimable and never minted; `classWeight` is deliberately
    ///         NOT reduced, so everyone else's pro-rata denominator stays
    ///         fixed and the forfeited share simply never mints — the
    ///         same semantics as rounding dust, and `classClaimed <=
    ///         CLASS_BUDGET` still holds structurally.
    struct ForfeitMarker {
        uint64 epoch;
        bool set;
    }

    /// @notice Per-curator L2 forfeiture marker (see struct doc).
    mapping(address curator => ForfeitMarker) public forfeitMarker;

    /// @notice L3 decaying loss score (WAD), stored at its value as of
    ///         `lastLossEpoch`. Read `currentLossScore` for the
    ///         lazily-decayed live value.
    mapping(address curator => uint256) public lossScoreWad;

    /// @notice Epoch at which `lossScoreWad` was last materialized; lazy
    ///         decay applies once per epoch elapsed since.
    mapping(address curator => uint256) public lastLossEpoch;

    // -----------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------

    event WeightAccrued(
        uint256 indexed epoch, Class indexed class_, address indexed user, uint256 amount
    );
    event WindowEntered(uint256 indexed positionId, uint256 initialDebt);
    event WindowSettled(
        uint256 indexed positionId, address indexed positionOwner, uint256 debtRetired
    );
    event EmissionsClaimed(
        uint256 indexed epoch, Class indexed class_, address indexed user, uint256 amount
    );
    event SacrificeSet(address indexed user, Class indexed class_, uint256 ratioWad);
    event CuratorLossReported(
        address indexed curator,
        uint256 lossRatioWad,
        uint256 lossScoreAfter,
        uint256 indexed forfeitEpoch
    );
    event Initialized(
        address cdp,
        address ltvDisco,
        address transmuter,
        address volTracker,
        address curatorRegistry
    );

    // -----------------------------------------------------------------
    // Errors
    // -----------------------------------------------------------------

    error NotDeployer(address caller);
    error NotCdp(address caller);
    error NotLtvDisco(address caller);
    error NotAffiliateSource(address caller);
    error NotListedVault(address caller);
    error AlreadyInitialized();
    error NotInitialized();
    error ZeroAddress();
    error ZeroUser();
    error EpochStillOpen(uint256 epoch);
    error SacrificeRatioTooHigh(uint256 ratioWad);
    error NothingToClaim();
    error NoActiveWindow(uint256 positionId);
    error StillInVolatileWindow(uint256 positionId);
    error RewardStillVesting(uint256 epoch, uint256 vestedAtEpoch);
    error RewardForfeited(uint256 epoch, uint256 forfeitEpoch);

    // -----------------------------------------------------------------
    // Constructor + one-shot wiring
    // -----------------------------------------------------------------

    constructor(IERC20 mbrn_) {
        if (address(mbrn_) == address(0)) revert ZeroAddress();
        mbrn = mbrn_;
        epochZero = uint64(block.timestamp);
        deployer = msg.sender;
    }

    /// @notice One-shot launch wiring. Deployer-only, callable once; after
    ///         this the contract has no privileged surface at all.
    function initialize(
        address cdp_,
        address ltvDisco_,
        address transmuter_,
        address volTracker_,
        address curatorRegistry_
    ) external {
        if (msg.sender != deployer) revert NotDeployer(msg.sender);
        if (cdp != address(0)) revert AlreadyInitialized();
        if (
            cdp_ == address(0) || ltvDisco_ == address(0) || transmuter_ == address(0)
                || volTracker_ == address(0) || curatorRegistry_ == address(0)
        ) {
            revert ZeroAddress();
        }
        cdp = cdp_;
        ltvDisco = ltvDisco_;
        transmuter = transmuter_;
        volTracker = IVolWindowSource(volTracker_);
        curatorRegistry = ICuratorRegistryIsListed(curatorRegistry_);
        emit Initialized(cdp_, ltvDisco_, transmuter_, volTracker_, curatorRegistry_);
    }

    // -----------------------------------------------------------------
    // Epoch clock
    // -----------------------------------------------------------------

    /// @notice The epoch currently accruing weight. Claims are only valid
    ///         for epochs strictly below this (weight must be final).
    function currentEpoch() public view returns (uint256) {
        return (block.timestamp - uint256(epochZero)) / EPOCH_DURATION_S;
    }

    // -----------------------------------------------------------------
    // Fee-sacrifice election
    // -----------------------------------------------------------------

    /// @notice Elect to give up `ratioWad` of your future fees in `class_`
    ///         for `(1 + ratioWad)x` points on them. Immediate, reversible,
    ///         per class — a curator can sacrifice RiskManager fees while
    ///         keeping Lender revenue whole. See `sacrificeRatioWad` for
    ///         why no gate is needed.
    function setSacrifice(Class class_, uint256 ratioWad) external {
        if (ratioWad > SACRIFICE_WAD) revert SacrificeRatioTooHigh(ratioWad);
        sacrificeRatioWad[msg.sender][class_] = ratioWad;
        emit SacrificeSet(msg.sender, class_, ratioWad);
    }

    // -----------------------------------------------------------------
    // Earn — LtvDisco hooks (Lender + RiskManager classes)
    // -----------------------------------------------------------------

    /// @inheritdoc IPointsAwardable
    /// @dev    Owner ruling: "depositors get points based on revenue".
    ///         Two feeders: LtvDisco reports a depositor's realized CDT
    ///         revenue share (`_claimRevenueInternal` STEP 4 residual); the
    ///         Transmuter reports realized tranche share-price appreciation
    ///         at exit (POINTS ONLY — no funds move, appreciation is not
    ///         carved from principal). Both are Lender-class revenue.
    function awardLenderRevenue(address lender, uint256 dollarValue) external {
        if (msg.sender != ltvDisco && msg.sender != transmuter) revert NotLtvDisco(msg.sender);
        if (lender == address(0)) revert ZeroUser();
        if (dollarValue == 0) return;
        _accrueFee(Class.Lender, lender, dollarValue);
    }

    /// @inheritdoc IPointsAwardable
    /// @dev    Auth: the peers that actually pay affiliate fees — the three
    ///         immutable organs (LtvDisco → Lender-class fees out of a
    ///         depositor's claim; Cdp → Borrower-class fees out of the
    ///         interest slice; Transmuter → Lender-class fees out of a
    ///         depositor's realized share-price appreciation, pointed not
    ///         paid) plus any LISTED curator vault (RiskManager-class share
    ///         of the curator fee) via the same factory-derived registry
    ///         eligibility gate as `awardCuratorFee`. The caller names the class
    ///         because only the caller knows whose activity generated the fee.
    function awardAffiliateFee(address affiliate, uint256 dollarValue, Class class_) external {
        if (msg.sender != ltvDisco && msg.sender != cdp && msg.sender != transmuter) {
            ICuratorRegistryIsListed registry = curatorRegistry;
            if (
                address(registry) == address(0) || !registry.isListed(msg.sender)
                    || !registry.incentivesEnabled(msg.sender)
            ) {
                revert NotAffiliateSource(msg.sender);
            }
        }
        if (affiliate == address(0)) revert ZeroUser();
        if (dollarValue == 0) return;
        _accrueFee(class_, affiliate, dollarValue);
    }

    /// @inheritdoc IPointsAwardable
    /// @dev    Auth: any vault the CuratorRegistry lists — the same
    ///         owner-audited-template trust root the redemption walk uses.
    ///         Called by the aligned pooled templates with the
    ///         curator leg's dollar value (1e18-normalized by the vault).
    ///
    ///         Shaping order (docs/CURATOR-INCENTIVE-ALIGNMENT.md):
    ///           base fee → L1 skin multiplier → L3 loss discount →
    ///           sacrifice `(1 + r)` inside `_accrueFee`.
    ///         `weight = dollarValue * f(skin)/1e18 * (1e18 - g)/1e18`
    ///         where `g = min(DISCOUNT_CAP, SLOPE * lossScore / 1e18)`
    ///         and `f` is 0 below the skin floor, else
    ///         `1e18 + sqrtWad(min(skin, TARGET)/TARGET)` capped at 2x.
    ///
    ///         The L3 earn-back (`lossScore -= gainRatioWad`, floored at
    ///         0) is applied FIRST and unconditionally — realized gains
    ///         repair the score even when the fee rounds to 0 or skin is
    ///         below the floor, because the gain is real either way.
    ///         The caller (audited template — the same trust root as the
    ///         award itself) measures both ratios; S3 wires the real
    ///         family-template measurements.
    function awardCuratorFee(
        address curator,
        uint256 dollarValue,
        uint256 skinRatioWad,
        uint256 gainRatioWad
    ) external {
        ICuratorRegistryIsListed registry = curatorRegistry;
        if (
            address(registry) == address(0) || !registry.isListed(msg.sender)
                || !registry.incentivesEnabled(msg.sender)
        ) {
            revert NotListedVault(msg.sender);
        }
        if (curator == address(0)) revert ZeroUser();

        // L3 earn-back on the lazily-decayed score, materialized now.
        uint256 e = currentEpoch();
        uint256 score = _decayedLossScore(curator, e);
        if (gainRatioWad != 0) {
            score = score > gainRatioWad ? score - gainRatioWad : 0;
        }
        lossScoreWad[curator] = score;
        lastLossEpoch[curator] = e;

        if (dollarValue == 0) return;

        // L1: floor-to-earn — below the floor the fee still pays out at
        // the vault, but RiskManager weight is zero.
        uint256 mult = _skinMultiplier(skinRatioWad);
        if (mult == 0) return;

        // L3: discount, capped so the curator always keeps marginal
        // upside (the large-loss deterrent is L2's forfeiture, not g).
        uint256 discount = MembraneMath.mulRatio(score, OWNER_TBD_LOSS_SLOPE_WAD, 1e18);
        if (discount > OWNER_TBD_DISCOUNT_CAP_WAD) discount = OWNER_TBD_DISCOUNT_CAP_WAD;

        uint256 shaped = MembraneMath.mulRatio(dollarValue, mult, 1e18);
        shaped = MembraneMath.mulRatio(shaped, 1e18 - discount, 1e18);
        if (shaped == 0) return;
        _accrueFee(Class.RiskManager, curator, shaped);
    }

    /// @notice Credit a curator-selected affiliate without allowing the split
    ///         to bypass the curator's RiskManager skin or loss discount. The
    ///         vault first calls `awardCuratorFee` to materialize earn-back;
    ///         this hook applies the worse of the curator and affiliate live
    ///         loss scores to the affiliate's own sacrifice-adjusted weight.
    function awardCuratorAffiliateFee(
        address affiliate,
        address curator,
        uint256 dollarValue,
        uint256 skinRatioWad
    ) external {
        ICuratorRegistryIsListed registry = curatorRegistry;
        if (
            address(registry) == address(0) || !registry.isListed(msg.sender)
                || !registry.incentivesEnabled(msg.sender)
        ) {
            revert NotListedVault(msg.sender);
        }
        if (affiliate == address(0) || curator == address(0)) revert ZeroUser();
        if (dollarValue == 0) return;

        uint256 mult = _skinMultiplier(skinRatioWad);
        if (mult == 0) return;
        uint256 e = currentEpoch();
        uint256 curatorScore = _decayedLossScore(curator, e);
        uint256 affiliateScore = _decayedLossScore(affiliate, e);
        uint256 score = curatorScore > affiliateScore ? curatorScore : affiliateScore;
        uint256 discount = MembraneMath.mulRatio(score, OWNER_TBD_LOSS_SLOPE_WAD, 1e18);
        if (discount > OWNER_TBD_DISCOUNT_CAP_WAD) discount = OWNER_TBD_DISCOUNT_CAP_WAD;
        uint256 shaped = MembraneMath.mulRatio(dollarValue, mult, 1e18);
        shaped = MembraneMath.mulRatio(shaped, 1e18 - discount, 1e18);
        if (shaped != 0) _accrueFee(Class.RiskManager, affiliate, shaped);
    }

    /// @inheritdoc IPointsAwardable
    /// @dev    L2 forfeiture + L3 loss accrual. Auth: same listed-vault
    ///         trust root as `awardCuratorFee`.
    ///
    ///         Forfeiture is coarse and curator-keyed: the report kills
    ///         the curator's RiskManager weight for every epoch still
    ///         inside the vesting window at report time — `[e - K, e]`
    ///         clamped at 0, where `e` is the report epoch. Epoch `e - K`
    ///         became claimable at the START of epoch `e`, so a report in
    ///         that same epoch still kills whatever was not yet claimed
    ///         (claim-vs-report race inside the boundary epoch is
    ///         deliberate — vested means A FULL EPOCH past the window).
    ///         Older epochs are untouched. Weight accrued to epoch `e`
    ///         AFTER this report is caught by the marker check in `claim`;
    ///         a later report permanentizes that kill by re-zeroing the
    ///         old marker epoch before overwriting the marker.
    ///
    ///         Sacrificed RiskManager fees ride the same `userWeight`
    ///         entries, so they vest and forfeit identically — the
    ///         sacrifice toggle is a survival signal, not a price (doc
    ///         §L2). RiskManager-class AFFILIATE weight also vests (the
    ///         claim gate is class-wide) but only forfeits on a report
    ///         against the affiliate's own address — forfeiture keys to
    ///         the reported curator address, nothing else.
    ///
    ///         `lossRatioWad` may be 0: a pure forfeiture signal (e.g. a
    ///         registry slash with no measured principal loss) still sets
    ///         the marker and zeroes the window.
    function reportCuratorLoss(address curator, uint256 lossRatioWad) external {
        ICuratorRegistryIsListed registry = curatorRegistry;
        // Auth: a listed vault (settle-loss path) OR the registry itself (the
        // legacy engine-only slash compatibility path; the current share route
        // does not invoke `CuratorRegistry.slash`). The registry IS the auth
        // trust root, more trusted than any single listed vault it lists.
        if (
            address(registry) == address(0)
                || (
                    msg.sender != address(registry)
                        && (!registry.isListed(msg.sender) || !registry.incentivesEnabled(msg.sender))
                )
        ) {
            revert NotListedVault(msg.sender);
        }
        if (curator == address(0)) revert ZeroUser();

        uint256 e = currentEpoch();

        // L3: decay-then-add on the same lazy schedule as awards.
        uint256 score = _decayedLossScore(curator, e) + lossRatioWad;
        lossScoreWad[curator] = score;
        lastLossEpoch[curator] = e;

        // L2: permanentize the previous marker's kill of its own report
        // epoch (the only epoch that can accrue weight after its report),
        // then eagerly zero this report's window and move the marker.
        ForfeitMarker memory m = forfeitMarker[curator];
        if (m.set && uint256(m.epoch) < e) {
            userWeight[uint256(m.epoch)][Class.RiskManager][curator] = 0;
        }
        uint256 from = e > OWNER_TBD_VESTING_EPOCHS ? e - OWNER_TBD_VESTING_EPOCHS : 0;
        for (uint256 k = from; k <= e; ++k) {
            userWeight[k][Class.RiskManager][curator] = 0;
        }
        forfeitMarker[curator] = ForfeitMarker({epoch: uint64(e), set: true});

        emit CuratorLossReported(curator, lossRatioWad, score, e);
    }

    // -----------------------------------------------------------------
    // Earn — Borrower class (volatility-window state machine)
    // -----------------------------------------------------------------

    /// @inheritdoc IPointsDebtSource
    /// @dev    PARITY: Rust `check_volatile_window_and_update`
    ///         (`positions.rs:3895-3934`). The CDP calls this after accrual
    ///         and before its own debt mutation, so `totalDebt` is the
    ///         pre-action debt — see the interface note for why that
    ///         ordering is load-bearing. Also cranks the volatility tracker
    ///         opportunistically, giving it the Rust "update on price
    ///         fetch" cadence without a keeper. The CDP wraps this call in
    ///         try/catch, so a failure here can never brick a repay.
    function onDebtAction(
        uint256 positionId,
        address positionOwner,
        uint256 totalDebt,
        bytes32[] calldata denoms
    ) external {
        if (msg.sender != cdp) revert NotCdp(msg.sender);
        IVolWindowSource tracker = volTracker;
        if (address(tracker) == address(0)) revert NotInitialized();

        // Opportunistic crank: at most one sample per asset per hour and
        // only on >=1% moves, so this is a no-op on almost every call.
        tracker.observeMany(denoms);

        bool inWindow = tracker.anyVolatile(denoms);
        WindowSnap storage s = windowSnap[positionId];

        if (inWindow) {
            if (!s.active) {
                // Window entry: snapshot once per continuous in-window
                // streak, never overwritten (positions.rs:3906-3908).
                s.active = true;
                s.initialDebt = _toUint128(totalDebt);
                emit WindowEntered(positionId, totalDebt);
            }
        } else if (s.active) {
            _settle(positionId, positionOwner, uint256(s.initialDebt), totalDebt);
        }
    }

    /// @notice Permissionless settle for a position whose window has closed
    ///         but which no CDP action has touched since. Mirrors Rust
    ///         `CheckManagementPoints` (`contracts.rs:2115-2187`): reverts
    ///         while any collateral asset is still volatile.
    /// @dev    Cranks the tracker first so a stale frozen-open window can
    ///         close in the same transaction that pokes it. Debt is read
    ///         from the CDP's stale-interest view — interest accrued since
    ///         the position's last touch is not folded in, which can only
    ///         overstate retired debt by that (small, rate-bounded) amount.
    ///         A deleted position (full close) reads owner == 0 and debt
    ///         == 0: the snapshot clears without award, matching Rust,
    ///         where the poke had no position to check either.
    function settleWindow(uint256 positionId) external {
        WindowSnap storage s = windowSnap[positionId];
        if (!s.active) revert NoActiveWindow(positionId);

        ICdpPositionReader reader = ICdpPositionReader(cdp);
        (bytes32[] memory assets,,,,,,,,) = reader.positionCollateral(positionId, address(0));

        IVolWindowSource tracker = volTracker;
        tracker.observeMany(assets);
        if (tracker.anyVolatile(assets)) revert StillInVolatileWindow(positionId);

        (, address positionOwner,,,,) = reader.position(positionId);
        uint256 currentDebt = reader.positionDebt(positionId);
        _settle(positionId, positionOwner, uint256(s.initialDebt), currentDebt);
    }

    /// @dev Window exit: clear unconditionally, award iff debt ended lower
    ///      (strict two-point comparison, positions.rs:3917-3918 /
    ///      contract.rs:480-486). Owner ruling: no high-water-mark.
    function _settle(
        uint256 positionId,
        address positionOwner,
        uint256 initialDebt,
        uint256 currentDebt
    ) private {
        delete windowSnap[positionId];
        uint256 retired = initialDebt > currentDebt ? initialDebt - currentDebt : 0;
        if (retired > 0 && positionOwner != address(0)) {
            _accrue(Class.Borrower, positionOwner, retired);
        }
        emit WindowSettled(positionId, positionOwner, retired);
    }

    // -----------------------------------------------------------------
    // Claim — pro-rata mint against a closed epoch's class budget
    // -----------------------------------------------------------------

    /// @notice Claim the caller's share of `epoch`'s `class_` budget.
    ///         `CLASS_BUDGET * userWeight / classWeight`, minted lazily.
    ///         Only closed epochs are claimable — an open epoch's class
    ///         weight is still moving, so shares are not final.
    ///
    ///         RiskManager class additionally VESTS (L2): claimable only
    ///         once `currentEpoch >= epoch + OWNER_TBD_VESTING_EPOCHS`,
    ///         and only if no forfeiture marker for the caller falls in
    ///         `[epoch, epoch + K]`. Borrower and Lender claims are
    ///         unchanged. This gates EVERYTHING riding RiskManager weight
    ///         — curator fees, sacrificed curator fees, and
    ///         RiskManager-class affiliate legs alike.
    function claim(uint256 epoch, Class class_) external nonReentrant returns (uint256 amount) {
        if (epoch >= currentEpoch()) revert EpochStillOpen(epoch);
        if (class_ == Class.RiskManager) {
            uint256 vestedAt = epoch + OWNER_TBD_VESTING_EPOCHS;
            if (currentEpoch() < vestedAt) revert RewardStillVesting(epoch, vestedAt);
            ForfeitMarker memory m = forfeitMarker[msg.sender];
            if (m.set && uint256(m.epoch) >= epoch && uint256(m.epoch) <= vestedAt) {
                revert RewardForfeited(epoch, uint256(m.epoch));
            }
        }
        uint256 w = userWeight[epoch][class_][msg.sender];
        if (w == 0) revert NothingToClaim();
        uint256 total = classWeight[epoch][class_];

        // Effects before the mint. w <= total, so amount <= CLASS_BUDGET
        // and the per-class per-epoch sum of claims cannot exceed the
        // budget — the formula is the cap.
        userWeight[epoch][class_][msg.sender] = 0;
        amount = MembraneMath.mulRatio(CLASS_BUDGET, w, total);
        if (amount == 0) revert NothingToClaim();
        classClaimed[epoch][class_] += amount;

        Tokenfactory.mint(mbrn, msg.sender, amount);
        emit EmissionsClaimed(epoch, class_, msg.sender, amount);
    }

    // -----------------------------------------------------------------
    // Views
    // -----------------------------------------------------------------

    /// @notice What `user` would receive from `claim(epoch, class_)` right
    ///         now. For the open epoch this is an estimate that shrinks as
    ///         other actors accrue weight.
    function pendingReward(uint256 epoch, Class class_, address user)
        external
        view
        returns (uint256)
    {
        uint256 w = userWeight[epoch][class_][user];
        if (w == 0) return 0;
        return MembraneMath.mulRatio(CLASS_BUDGET, w, classWeight[epoch][class_]);
    }

    /// @notice The lazily-decayed live L3 loss score for `curator` —
    ///         `lossScoreWad` decayed once per epoch elapsed since
    ///         `lastLossEpoch`, without materializing the write.
    function currentLossScore(address curator) external view returns (uint256) {
        return _decayedLossScore(curator, currentEpoch());
    }

    // -----------------------------------------------------------------
    // Internals
    // -----------------------------------------------------------------

    /// @dev Fee-backed accrual: applies the caller's sacrifice multiplier
    ///      `(1 + r)` for the class. The payer contract reads the same
    ///      ratio in the same transaction to redirect the fee money, so
    ///      multiplier and sacrifice can never diverge. `dollarValue` is
    ///      always the FULL pre-sacrifice fee value.
    function _accrueFee(Class class_, address user, uint256 dollarValue) private {
        uint256 r = sacrificeRatioWad[user][class_];
        uint256 weighted = r == 0
            ? dollarValue
            : MembraneMath.mulRatio(dollarValue, SACRIFICE_WAD + r, SACRIFICE_WAD);
        _accrue(class_, user, weighted);
    }

    /// @dev Weight lands in the epoch current at accrual time. A window
    ///      spanning an epoch boundary credits the epoch it settles in.
    function _accrue(Class class_, address user, uint256 amount) private {
        uint256 e = currentEpoch();
        userWeight[e][class_][user] += amount;
        classWeight[e][class_] += amount;
        emit WeightAccrued(e, class_, user, amount);
    }

    /// @dev L1 skin multiplier `f` (WAD):
    ///        skin <  FLOOR                → 0 (floor-to-earn)
    ///        skin >= FLOOR                → 1e18 + sqrtWad(min(skin, TARGET) / TARGET)
    ///      capped at OWNER_TBD_SKIN_MULT_CAP_WAD. `sqrtWad(x)` for a WAD
    ///      ratio `x <= 1e18` is `isqrt(x * 1e18)` (exact at both ends:
    ///      sqrtWad(1e18) = 1e18). Concave by construction — marginal skin
    ///      always helps but cannot be farmed (doc §L1). NOTE: at the
    ///      floor exactly, f = 1e18 + sqrt(FLOOR/TARGET)·1e18 ≈ 1.316e18
    ///      with the proposed numbers — the doc's prose "1x at the floor"
    ///      is approximate; its own formula (implemented here verbatim)
    ///      gives ~1.32x. Flagged for the owner's parameter ruling.
    function _skinMultiplier(uint256 skinRatioWad) private pure returns (uint256) {
        if (skinRatioWad < OWNER_TBD_SKIN_FLOOR_WAD) return 0;
        uint256 s = skinRatioWad > OWNER_TBD_SKIN_TARGET_WAD
            ? OWNER_TBD_SKIN_TARGET_WAD
            : skinRatioWad;
        uint256 ratio = MembraneMath.mulRatio(s, 1e18, OWNER_TBD_SKIN_TARGET_WAD);
        uint256 mult = 1e18 + MembraneMath.isqrt(ratio * 1e18);
        return mult > OWNER_TBD_SKIN_MULT_CAP_WAD ? OWNER_TBD_SKIN_MULT_CAP_WAD : mult;
    }

    /// @dev L3 lazy decay: `score * ((1e18 - DECAY)/1e18)^elapsed`, one
    ///      step per epoch elapsed since `lastLossEpoch`, loop capped at
    ///      `LOSS_DECAY_MAX_ITER` (see the constant's doc for why the
    ///      residual past 32 steps is sub-economic). Elapsed is small in
    ///      practice — any award or report materializes the score and
    ///      resets the clock.
    function _decayedLossScore(address curator, uint256 nowEpoch)
        private
        view
        returns (uint256 score)
    {
        score = lossScoreWad[curator];
        if (score == 0) return 0;
        uint256 elapsed = nowEpoch - lastLossEpoch[curator];
        if (elapsed == 0) return score;
        if (elapsed > LOSS_DECAY_MAX_ITER) elapsed = LOSS_DECAY_MAX_ITER;
        uint256 keep = 1e18 - OWNER_TBD_LOSS_DECAY_WAD;
        for (uint256 i; i < elapsed; ++i) {
            score = MembraneMath.mulRatio(score, keep, 1e18);
            if (score == 0) break;
        }
    }

    /// @dev Saturating narrow. CDT debt above 3.4e20 whole tokens is not a
    ///      reachable state; saturation beats a silent wrap regardless.
    function _toUint128(uint256 x) private pure returns (uint128) {
        return x > type(uint128).max ? type(uint128).max : uint128(x);
    }
}
