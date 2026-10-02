// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {MembraneMath} from "./lib/Math.sol";
import {Tokenfactory} from "./lib/Tokenfactory.sol";
import {CuratorTenure} from "./lib/CuratorTenure.sol";
import {ICuratorVestingLedger} from "./CuratorVestingLedger.sol";
import {
    IPointsAwardable,
    IPointsDebtSource,
    IVolWindowSource,
    ICuratorRegistryIsListed,
    ICdpPositionReader,
    PointsSystem
} from "./PointsSystem.sol";

/// @title  PointsSystemV2
/// @notice PORT-ONLY. Curator-points v2 bucket model
///         (docs/CURATOR-POINTS-ACQUISITION-PLAN.md §1b/§1c/§3, owner rulings
///         R1/R9/R11 2026-10-02). Built ALONGSIDE `PointsSystem` (v1), which
///         stays deployed and untouched until `feat/curator-incentives-
///         integration` lands (plan §1e F-9); swapping the deploy wiring to
///         this contract is a later, separate step. ABI-compatible with every
///         v1 payer (`IPointsAwardable` + `IPointsDebtSource`), so the swap
///         needs no payer bytecode change.
///
///         Fixed MBRN buckets per 30-day epoch (R9 — no conversion rate; the
///         per-point price floats, the supplied MBRN does not):
///
///           | Bucket         | MBRN/epoch | Weight                                   |
///           |----------------|-----------:|------------------------------------------|
///           | CuratorVested  |   200,000  | curator value × tenure w (1.2→2.0)       |
///           | CuratorLiquid  |   100,000  | curator value                            |
///           | Borrower       |    50,000  | debt retired across vol windows (v1)     |
///           | LenderRevenue  |    25,000  | Transmuter realized appreciation (+aff.) |
///
///         (The 50K lender-acquisition bucket is a separate contract — its
///         trigger is still an open decision, plan §1e F-4.)
///
///         Curator value (R1/R11):
///         - Disco stakers: realized LtvDisco revenue (`awardLenderRevenue`
///           from LtvDisco is a CURATOR feed under R1).
///         - Vault curators: protocol yield paid by the vault
///           (`awardCuratorFee`'s `dollarValue`; R11 — the caller-side switch
///           from curator fee to protocol yield lands with the vault
///           templates), shaped by the skin multiplier. The skin DEFINITION
///           (bond vs own shares) is open (plan F-8) and is measured by the
///           caller, so this contract is agnostic to it.
///
///         Vested bucket claims never mint: they open a 4-year tranche in
///         `CuratorVestingLedger`. Realized curator losses burn unvested
///         points (`reportCuratorLoss` → ledger slash mirror), replacing v1's
///         L2 epoch forfeiture and L3 loss discount (both DROPPED, R11).
///
///         No owner, no tunables. Every OWNER_TBD_* constant is a placeholder
///         for an open decision and is listed in the plan.
contract PointsSystemV2 is ReentrancyGuard, IPointsAwardable, IPointsDebtSource {
    // -----------------------------------------------------------------
    // Constants — buckets (R9)
    // -----------------------------------------------------------------

    uint256 public constant EPOCH_DURATION_S = 30 days;
    uint256 public constant BUDGET_CURATOR_VESTED = 200_000e18;
    uint256 public constant BUDGET_CURATOR_LIQUID = 100_000e18;
    uint256 public constant BUDGET_BORROWER = 50_000e18;
    uint256 public constant BUDGET_LENDER_REVENUE = 25_000e18;

    uint256 public constant WAD = 1e18;
    uint256 public constant SACRIFICE_WAD = 1e18;

    // -----------------------------------------------------------------
    // Constants — OWNER-TBD placeholders (plan §3 C3, §1d C-6, §1e F-6)
    // -----------------------------------------------------------------

    /// @notice Tenure resets after this many fully idle epochs (design open
    ///         decision 2). Placeholder.
    uint256 public constant OWNER_TBD_TENURE_GAP_EPOCHS = 3;

    /// @notice Skin floor-to-earn for VAULT curators (kept, R11). Below it
    ///         the vault curator earns no points. Placeholder (v1 value).
    uint256 public constant OWNER_TBD_SKIN_FLOOR_WAD = 1e16;

    /// @notice Skin ratio at which the sqrt multiplier saturates. Placeholder.
    uint256 public constant OWNER_TBD_SKIN_TARGET_WAD = 1e17;

    /// @notice Skin multiplier cap. Placeholder.
    uint256 public constant OWNER_TBD_SKIN_MULT_CAP_WAD = 2e18;

    /// @notice Per-incident cap on the fraction of unvested points a realized
    ///         loss burns (plan F-6). 1e18 = uncapped, i.e. the owner's stated
    ///         "burn by ratio" rule; the proposed alternative is 1e17 (10%,
    ///         matching the registry's per-incident slash cap). Placeholder.
    uint256 public constant OWNER_TBD_BURN_CAP_WAD = 1e18;

    // -----------------------------------------------------------------
    // Types
    // -----------------------------------------------------------------

    enum Bucket {
        Borrower,
        LenderRevenue,
        CuratorLiquid,
        CuratorVested
    }

    struct WindowSnap {
        uint128 initialDebt;
        bool active;
    }

    struct Tenure {
        uint64 firstCurationTs;
        uint64 lastActiveEpochPlusOne; // 0 = never active
    }

    // -----------------------------------------------------------------
    // Immutables + one-shot wiring
    // -----------------------------------------------------------------

    IERC20 public immutable mbrn;
    uint64 public immutable epochZero;
    address public immutable deployer;

    address public cdp;
    address public ltvDisco;
    address public transmuter;
    IVolWindowSource public volTracker;
    ICuratorRegistryIsListed public curatorRegistry;
    ICuratorVestingLedger public vestingLedger;

    // -----------------------------------------------------------------
    // State
    // -----------------------------------------------------------------

    mapping(uint256 epoch => mapping(Bucket => uint256)) public bucketWeight;
    mapping(uint256 epoch => mapping(Bucket => mapping(address user => uint256))) public userWeight;
    mapping(uint256 epoch => mapping(Bucket => uint256)) public bucketClaimed;

    mapping(uint256 positionId => WindowSnap) public windowSnap;
    mapping(address user => mapping(PointsSystem.Class => uint256)) public sacrificeRatioWad;
    mapping(address curator => Tenure) public tenure;

    // -----------------------------------------------------------------
    // Events / errors
    // -----------------------------------------------------------------

    event Initialized(
        address cdp,
        address ltvDisco,
        address transmuter,
        address volTracker,
        address curatorRegistry,
        address vestingLedger
    );
    event WeightAccrued(
        uint256 indexed epoch, Bucket indexed bucket, address indexed user, uint256 amount
    );
    event TenureStarted(address indexed curator, uint64 firstCurationTs);
    event WindowEntered(uint256 indexed positionId, uint256 initialDebt);
    event WindowSettled(
        uint256 indexed positionId, address indexed positionOwner, uint256 debtRetired
    );
    event EmissionsClaimed(
        uint256 indexed epoch, Bucket indexed bucket, address indexed user, uint256 amount
    );
    event SacrificeSet(address indexed user, PointsSystem.Class indexed class_, uint256 ratioWad);
    event CuratorLossReported(address indexed curator, uint256 lossRatioWad, uint256 burned);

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
    error NotClaimant(address caller, address user);
    error NoActiveWindow(uint256 positionId);
    error StillInVolatileWindow(uint256 positionId);

    // -----------------------------------------------------------------
    // Constructor + wiring
    // -----------------------------------------------------------------

    constructor(IERC20 mbrn_) {
        if (address(mbrn_) == address(0)) revert ZeroAddress();
        mbrn = mbrn_;
        epochZero = uint64(block.timestamp);
        deployer = msg.sender;
    }

    function initialize(
        address cdp_,
        address ltvDisco_,
        address transmuter_,
        address volTracker_,
        address curatorRegistry_,
        address vestingLedger_
    ) external {
        if (msg.sender != deployer) revert NotDeployer(msg.sender);
        if (cdp != address(0)) revert AlreadyInitialized();
        if (
            cdp_ == address(0) || ltvDisco_ == address(0) || transmuter_ == address(0)
                || volTracker_ == address(0) || curatorRegistry_ == address(0)
                || vestingLedger_ == address(0)
        ) revert ZeroAddress();
        cdp = cdp_;
        ltvDisco = ltvDisco_;
        transmuter = transmuter_;
        volTracker = IVolWindowSource(volTracker_);
        curatorRegistry = ICuratorRegistryIsListed(curatorRegistry_);
        vestingLedger = ICuratorVestingLedger(vestingLedger_);
        emit Initialized(cdp_, ltvDisco_, transmuter_, volTracker_, curatorRegistry_, vestingLedger_);
    }

    function currentEpoch() public view returns (uint256) {
        return (block.timestamp - uint256(epochZero)) / EPOCH_DURATION_S;
    }

    function budgetOf(Bucket b) public pure returns (uint256) {
        if (b == Bucket.CuratorVested) return BUDGET_CURATOR_VESTED;
        if (b == Bucket.CuratorLiquid) return BUDGET_CURATOR_LIQUID;
        if (b == Bucket.Borrower) return BUDGET_BORROWER;
        return BUDGET_LENDER_REVENUE;
    }

    // -----------------------------------------------------------------
    // Fee sacrifice (unchanged semantics from v1; R2)
    // -----------------------------------------------------------------

    /// @notice Keyed by the CLASS the payer reads (`PointsSystem.Class`), so a
    ///         payer's redirect and this contract's `(1 + r)` multiplier can
    ///         never diverge — e.g. LtvDisco reads the `Lender` election for
    ///         Disco stakers even though R1 routes their points to curator
    ///         buckets.
    function setSacrifice(PointsSystem.Class class_, uint256 ratioWad) external {
        if (ratioWad > SACRIFICE_WAD) revert SacrificeRatioTooHigh(ratioWad);
        sacrificeRatioWad[msg.sender][class_] = ratioWad;
        emit SacrificeSet(msg.sender, class_, ratioWad);
    }

    // -----------------------------------------------------------------
    // Earn — fee-backed feeds
    // -----------------------------------------------------------------

    /// @inheritdoc IPointsAwardable
    /// @dev R1: LtvDisco depositors are risk curators ⇒ curator buckets with
    ///      tenure. The Transmuter feed is lender revenue ⇒ LenderRevenue.
    function awardLenderRevenue(address lender, uint256 dollarValue) external {
        if (msg.sender != ltvDisco && msg.sender != transmuter) revert NotLtvDisco(msg.sender);
        if (lender == address(0)) revert ZeroUser();
        if (dollarValue == 0) return;
        uint256 w = _sacrificed(lender, PointsSystem.Class.Lender, dollarValue);
        if (msg.sender == ltvDisco) {
            _accrueCurator(lender, w);
        } else {
            _accrue(Bucket.LenderRevenue, lender, w);
        }
    }

    /// @inheritdoc IPointsAwardable
    /// @dev Affiliates earn in the bucket of the activity that generated the
    ///      fee (R3), liquid only — affiliates are not retained talent, so no
    ///      vested layer and no tenure.
    function awardAffiliateFee(address affiliate, uint256 dollarValue, PointsSystem.Class class_)
        external
    {
        bool listed;
        if (msg.sender != ltvDisco && msg.sender != cdp && msg.sender != transmuter) {
            ICuratorRegistryIsListed registry = curatorRegistry;
            if (address(registry) == address(0) || !registry.isListed(msg.sender)) {
                revert NotAffiliateSource(msg.sender);
            }
            listed = true;
        }
        if (affiliate == address(0)) revert ZeroUser();
        if (dollarValue == 0) return;
        uint256 w = _sacrificed(affiliate, class_, dollarValue);
        Bucket b;
        if (class_ == PointsSystem.Class.Borrower) {
            b = Bucket.Borrower;
        } else if (listed || msg.sender == ltvDisco || class_ == PointsSystem.Class.RiskManager) {
            // Curator-generated fees (Disco stakers under R1, vault curators).
            b = Bucket.CuratorLiquid;
        } else {
            b = Bucket.LenderRevenue;
        }
        _accrue(b, affiliate, w);
    }

    /// @inheritdoc IPointsAwardable
    /// @dev R11: `dollarValue` is the protocol yield the vault paid. Skin
    ///      floor + multiplier kept (definition measured by the caller, F-8).
    ///      `gainRatioWad` is ignored — the L3 loss score is DROPPED (R11).
    function awardCuratorFee(
        address curator,
        uint256 dollarValue,
        uint256 skinRatioWad,
        uint256 /* gainRatioWad */
    ) external {
        ICuratorRegistryIsListed registry = curatorRegistry;
        if (address(registry) == address(0) || !registry.isListed(msg.sender)) {
            revert NotListedVault(msg.sender);
        }
        if (curator == address(0)) revert ZeroUser();
        if (dollarValue == 0) return;
        uint256 mult = _skinMultiplier(skinRatioWad);
        if (mult == 0) return;
        uint256 shaped = MembraneMath.mulRatio(dollarValue, mult, WAD);
        _accrueCurator(curator, _sacrificed(curator, PointsSystem.Class.RiskManager, shaped));
    }

    /// @inheritdoc IPointsAwardable
    /// @dev Burns `min(lossRatio, BURN_CAP) × U` of the curator's unvested
    ///      balance through the vesting ledger (R10/R11; F-6 cap open). Auth
    ///      unchanged from v1: a listed vault or the registry itself.
    function reportCuratorLoss(address curator, uint256 lossRatioWad) external {
        ICuratorRegistryIsListed registry = curatorRegistry;
        if (
            address(registry) == address(0)
                || (msg.sender != address(registry) && !registry.isListed(msg.sender))
        ) revert NotListedVault(msg.sender);
        if (curator == address(0)) revert ZeroUser();
        uint256 frac = lossRatioWad > WAD ? WAD : lossRatioWad;
        if (frac > OWNER_TBD_BURN_CAP_WAD) frac = OWNER_TBD_BURN_CAP_WAD;
        uint256 burned;
        if (frac != 0) burned = vestingLedger.applySlashMirror(curator, frac, type(uint256).max);
        emit CuratorLossReported(curator, lossRatioWad, burned);
    }

    // -----------------------------------------------------------------
    // Earn — Borrower bucket (v1 volatility-window machine, unchanged)
    // -----------------------------------------------------------------

    /// @inheritdoc IPointsDebtSource
    function onDebtAction(
        uint256 positionId,
        address positionOwner,
        uint256 totalDebt,
        bytes32[] calldata denoms
    ) external {
        if (msg.sender != cdp) revert NotCdp(msg.sender);
        IVolWindowSource tracker = volTracker;
        if (address(tracker) == address(0)) revert NotInitialized();
        tracker.observeMany(denoms);
        bool inWindow = tracker.anyVolatile(denoms);
        WindowSnap storage s = windowSnap[positionId];
        if (inWindow) {
            if (!s.active) {
                s.active = true;
                s.initialDebt = totalDebt > type(uint128).max ? type(uint128).max : uint128(totalDebt);
                emit WindowEntered(positionId, totalDebt);
            }
        } else if (s.active) {
            _settle(positionId, positionOwner, uint256(s.initialDebt), totalDebt);
        }
    }

    function settleWindow(uint256 positionId) external {
        WindowSnap storage s = windowSnap[positionId];
        if (!s.active) revert NoActiveWindow(positionId);
        ICdpPositionReader reader = ICdpPositionReader(cdp);
        (bytes32[] memory assets,,,,,,,,) = reader.positionCollateral(positionId, address(0));
        IVolWindowSource tracker = volTracker;
        tracker.observeMany(assets);
        if (tracker.anyVolatile(assets)) revert StillInVolatileWindow(positionId);
        (, address positionOwner,,,,) = reader.position(positionId);
        _settle(positionId, positionOwner, uint256(s.initialDebt), reader.positionDebt(positionId));
    }

    function _settle(uint256 positionId, address owner_, uint256 initialDebt, uint256 currentDebt)
        private
    {
        delete windowSnap[positionId];
        uint256 retired = initialDebt > currentDebt ? initialDebt - currentDebt : 0;
        if (retired > 0 && owner_ != address(0)) _accrue(Bucket.Borrower, owner_, retired);
        emit WindowSettled(positionId, owner_, retired);
    }

    // -----------------------------------------------------------------
    // Claim
    // -----------------------------------------------------------------

    /// @notice Claim `user`'s share of a CLOSED epoch's bucket. Liquid
    ///         buckets mint to `user`; only `user` may claim them. The vested
    ///         bucket mints nothing — it opens a tranche in the vesting ledger
    ///         — and is permissionless (anyone may start a curator's timer;
    ///         starting earlier only vests earlier).
    function claim(uint256 epoch, Bucket bucket, address user)
        external
        nonReentrant
        returns (uint256 amount)
    {
        if (epoch >= currentEpoch()) revert EpochStillOpen(epoch);
        if (bucket != Bucket.CuratorVested && user != msg.sender) revert NotClaimant(msg.sender, user);
        uint256 w = userWeight[epoch][bucket][user];
        if (w == 0) revert NothingToClaim();
        userWeight[epoch][bucket][user] = 0;
        amount = MembraneMath.mulRatio(budgetOf(bucket), w, bucketWeight[epoch][bucket]);
        if (amount == 0) revert NothingToClaim();
        bucketClaimed[epoch][bucket] += amount;
        if (bucket == Bucket.CuratorVested) {
            vestingLedger.addTranche(user, amount);
        } else {
            Tokenfactory.mint(mbrn, user, amount);
        }
        emit EmissionsClaimed(epoch, bucket, user, amount);
    }

    // -----------------------------------------------------------------
    // Views
    // -----------------------------------------------------------------

    function pendingReward(uint256 epoch, Bucket bucket, address user)
        external
        view
        returns (uint256)
    {
        uint256 w = userWeight[epoch][bucket][user];
        if (w == 0) return 0;
        return MembraneMath.mulRatio(budgetOf(bucket), w, bucketWeight[epoch][bucket]);
    }

    /// @notice Tenure weight the curator would accrue at right now (WAD),
    ///         including a pending gap reset.
    function tenureWeight(address curator) public view returns (uint256) {
        Tenure memory t = tenure[curator];
        if (t.lastActiveEpochPlusOne == 0 || _gapExpired(t, currentEpoch())) {
            return CuratorTenure.W_START_WAD;
        }
        return CuratorTenure.weightWad(t.firstCurationTs, block.timestamp);
    }

    // -----------------------------------------------------------------
    // Internals
    // -----------------------------------------------------------------

    function _sacrificed(address user, PointsSystem.Class class_, uint256 value)
        private
        view
        returns (uint256)
    {
        uint256 r = sacrificeRatioWad[user][class_];
        return r == 0 ? value : MembraneMath.mulRatio(value, SACRIFICE_WAD + r, SACRIFICE_WAD);
    }

    /// @dev Curator accrual: `v` into the liquid bucket, `v × w(tenure)` into
    ///      the vested bucket. Tenure is (re)started on first activity or
    ///      after a gap longer than OWNER_TBD_TENURE_GAP_EPOCHS, and the
    ///      weight is read at accrual time (a later reset never rewrites an
    ///      accrued epoch).
    function _accrueCurator(address curator, uint256 v) private {
        uint256 e = currentEpoch();
        Tenure storage t = tenure[curator];
        if (t.lastActiveEpochPlusOne == 0 || _gapExpired(t, e)) {
            t.firstCurationTs = uint64(block.timestamp);
            emit TenureStarted(curator, uint64(block.timestamp));
        }
        t.lastActiveEpochPlusOne = uint64(e + 1);
        uint256 w = CuratorTenure.weightWad(t.firstCurationTs, block.timestamp);
        _accrue(Bucket.CuratorLiquid, curator, v);
        _accrue(Bucket.CuratorVested, curator, MembraneMath.mulRatio(v, w, WAD));
    }

    function _gapExpired(Tenure memory t, uint256 e) private pure returns (bool) {
        uint256 last = uint256(t.lastActiveEpochPlusOne) - 1;
        return e > last + OWNER_TBD_TENURE_GAP_EPOCHS;
    }

    function _accrue(Bucket b, address user, uint256 amount) private {
        if (amount == 0) return;
        uint256 e = currentEpoch();
        userWeight[e][b][user] += amount;
        bucketWeight[e][b] += amount;
        emit WeightAccrued(e, b, user, amount);
    }

    /// @dev v1 L1 multiplier: 0 below the floor, else 1 + sqrt(min(s,T)/T),
    ///      capped. Kept per R11 ("skin multiplier I like").
    function _skinMultiplier(uint256 skinRatioWad) private pure returns (uint256) {
        if (skinRatioWad < OWNER_TBD_SKIN_FLOOR_WAD) return 0;
        uint256 s = skinRatioWad > OWNER_TBD_SKIN_TARGET_WAD ? OWNER_TBD_SKIN_TARGET_WAD : skinRatioWad;
        uint256 ratio = MembraneMath.mulRatio(s, WAD, OWNER_TBD_SKIN_TARGET_WAD);
        uint256 mult = WAD + MembraneMath.isqrt(ratio * WAD);
        return mult > OWNER_TBD_SKIN_MULT_CAP_WAD ? OWNER_TBD_SKIN_MULT_CAP_WAD : mult;
    }
}
