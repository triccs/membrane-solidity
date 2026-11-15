// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math as OZMath} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPointsAwardable, PointsSystem} from "./PointsSystem.sol";

/// @title  SacrificeLedger — keeper-free fee-sacrifice tithe ledger
/// @notice Satellite of the Transmuter (owner ruling 2026-08-23: sacrifice
///         logic lives OUTSIDE the EIP-170-red Transmuter). Implements
///         docs/SACRIFICE-TITHE-LEDGER.md: per-tranche cumulative
///         yield-per-share accumulators, per-sacrificer tithe DEBT `d`
///         (accrued linearly as r·vt·ΔY between touches), an O(1)
///         aggregate `D`, and pari passu loss scaling via a π index
///         (k = (T−L)/T, MIN_PI floor, epoch bump on full wipe).
///
///         THE one quoted rate everywhere is ρ = (T + D)/S. Claims:
///         non-sacrificer `vt·ρ`; sacrificer `vt·ρ − d` (zero-floored —
///         the clamp provably never binds outside the MIN_PI regime, see
///         spec §6). NO burns anywhere; exits debit. Σ claims == T at all
///         times (identity 4), every exit/mint leaves ρ invariant
///         (identities 1-2), yield only raises ρ (identity 3), and
///         non-sacrificer payouts are order-independent to ≤1 wei per
///         prior exit (identity 5) — all model-checked in
///         specs/models/sacrifice_tithe_model.py (3000 random
///         interleavings + 1500 order permutations).
///
/// @dev    AUTH: every mutating hook is Transmuter-only. Wiring is
///         SET-ONCE deployer-gated (PointsSystem house pattern). The
///         ledger keeps its own `vt` mirror per (user, tranche), updated
///         by the Transmuter at every share mutation — the same
///         exhaustiveness contract as the Transmuter's costBasis.
///         Overflow bounds: aggregate products `r·vt·yPi` are computed
///         with plain 256-bit ops; with r ≤ 1e18, per-tranche supply
///         ≤ 1e27 and the MIN_PI-floored accumulator, products stay
///         < 1e76 — an overflow reverts loudly rather than corrupting.
contract SacrificeLedger {
    // -----------------------------------------------------------------
    // Constants
    // -----------------------------------------------------------------

    uint256 internal constant WAD = 1e18;
    uint256 internal constant WAD2 = 1e36;
    /// @notice Fixed-point scale for the dormant paid lender-yield index.
    /// @dev The 36-decimal scale preserves sub-native ownership across touches.
    uint256 public constant PAID_YIELD_SCALE = 1e36;
    /// @dev Debt is stored in RAW² units: `raw2 = value·WAD³/π_at_accrual`,
    ///      i.e. the exact product `r·vt·ΔyPi` with NO division at
    ///      materialization. real value now = `raw2·π_now/WAD³`. This makes
    ///      every touch EXACTLY D-preserving (no floor dust enters or
    ///      leaves D when pending moves to stored), which is what lets the
    ///      ρ-based T-9 rate assert hold without tolerance.
    uint256 internal constant WAD3 = 1e54;

    /// @notice π floor (spec §6): below this, debts stop shrinking on
    ///         losses — sacrificers owe slightly MORE than pari passu
    ///         (pool-safe). Engaging it needs ~1e12 cumulative writedown.
    uint256 public constant MIN_PI = 1e6;

    // -----------------------------------------------------------------
    // Storage
    // -----------------------------------------------------------------

    struct TrancheLedger {
        uint256 yPts; // cumulative yield-per-share (WAD), points arm
        uint256 yPi; // π-divided tithe accumulator
        uint256 pi; // debt-scale index (0 ⇒ uninitialized ⇒ WAD)
        uint64 epoch; // bumps only on full wipe
        uint256 sumRVt; // Σ r_u·vt_u (exact products)
        uint256 sumQ; // Σ r_u·vt_u·yPiEntry_u (exact products)
        uint256 storedDRaw; // Σ materialized d_raw (π-units)
    }

    struct UserLedger {
        uint256 vt; // ledger-side share mirror
        uint256 r; // cached sacrifice ratio (WAD, ≤ 1e18)
        uint256 yPiEntry; // tithe anchor
        uint256 dRaw; // materialized debt, π-units
        uint256 ptsAnchor; // points anchor (yPts units)
        uint64 epoch; // last-seen tranche epoch
    }

    /// @notice Append-only time integral checkpoint. `value` applies from
    ///         `timestamp` onward; `cumulative` is the exact value-seconds
    ///         accumulated strictly before that timestamp.
    struct ShareCheckpoint {
        uint64 timestamp;
        uint256 value;
        uint256 cumulative;
    }

    /// @dev Policy-neutral ownership accounting for lender yield that an
    ///      upstream component has already allocated to this exact tranche.
    struct PaidYieldTranche {
        uint256 indexWhole;
        uint256 indexFraction;
        uint256 totalInputNative;
        uint256 indexedNative;
        uint256 indexedFraction;
    }

    struct PaidYieldUser {
        uint256 entryWhole;
        uint256 entryFraction;
        uint256 claimableNative;
        uint256 remainderScaled;
    }

    mapping(bytes32 => mapping(bool => TrancheLedger)) internal _tranches;
    mapping(address => mapping(bytes32 => mapping(bool => UserLedger))) internal _users;

    /// @dev Neutral ownership facts for delayed lender-yield attribution.
    ///      These histories deliberately carry no allocation, claim, dust, or
    ///      junior/senior preference policy. A later waterfall may read exact
    ///      share-time over any closed interval without iterating holders.
    mapping(bytes32 => mapping(bool => uint256)) internal _historyTotalVt;
    mapping(bytes32 => mapping(bool => ShareCheckpoint[])) internal _totalShareHistory;
    mapping(address => mapping(bytes32 => mapping(bool => ShareCheckpoint[]))) internal _userShareHistory;
    mapping(bytes32 => mapping(bool => PaidYieldTranche)) internal _paidYieldTranches;
    mapping(address => mapping(bytes32 => mapping(bool => PaidYieldUser))) internal _paidYieldUsers;

    /// @notice Deployer — only ever used to gate the one-shot wiring.
    address public immutable deployer;
    /// @notice The Transmuter — sole authorized caller of mutating hooks.
    address public transmuter;
    /// @notice PointsSystem — read-only source of sacrifice ratios.
    address public points;

    // -----------------------------------------------------------------
    // Events / errors
    // -----------------------------------------------------------------

    event Wired(address transmuter, address points);
    event TitheAccrued(address indexed user, bytes32 indexed asset, bool junior, uint256 dRawDelta);
    event TrancheWiped(bytes32 indexed asset, bool junior, uint64 newEpoch);
    event PaidLenderYieldIndexed(
        bytes32 indexed asset,
        bool junior,
        uint256 amountNative,
        uint256 supply,
        uint256 indexDeltaWhole,
        uint256 indexDeltaFraction,
        uint256 indexedNativeDelta,
        uint256 indexedFractionDelta
    );
    event PaidLenderYieldConsumed(address indexed lender, bytes32 indexed asset, bool junior, uint256 amountNative);

    error NotDeployer(address caller);
    error NotTransmuter(address caller);
    error AlreadyWired();
    error ZeroAddress();
    error InvalidHistoryWindow(uint256 start, uint256 end, uint256 nowTs);
    error PaidYieldOverConsumption(uint256 requestedNative, uint256 availableNative);

    modifier onlyTransmuter() {
        if (msg.sender != transmuter) revert NotTransmuter(msg.sender);
        _;
    }

    constructor() {
        deployer = msg.sender;
    }

    /// @notice One-shot wiring (deployer-gated, house pattern).
    function initialize(address transmuter_, address points_) external {
        if (msg.sender != deployer) revert NotDeployer(msg.sender);
        if (transmuter != address(0)) revert AlreadyWired();
        if (transmuter_ == address(0) || points_ == address(0)) revert ZeroAddress();
        transmuter = transmuter_;
        points = points_;
        emit Wired(transmuter_, points_);
    }

    // -----------------------------------------------------------------
    // Internal math
    // -----------------------------------------------------------------

    function _pi(TrancheLedger storage t) internal view returns (uint256) {
        uint256 p = t.pi;
        return p == 0 ? WAD : p;
    }

    /// @dev Aggregate pending tithe in raw² units — EXACT (no division).
    ///      `sumQ ≤ sumRVt·yPi` holds structurally (anchors monotone ≤ yPi).
    function _pendingDRaw(TrancheLedger storage t) internal view returns (uint256) {
        uint256 srv = t.sumRVt;
        if (srv == 0) return 0;
        return srv * t.yPi - t.sumQ;
    }

    /// @dev Total outstanding tithe D in value units (single floor at the
    ///      read — spec §5: understating D understates ρ, pool-safe).
    function _D(TrancheLedger storage t) internal view returns (uint256) {
        return OZMath.mulDiv(t.storedDRaw + _pendingDRaw(t), _pi(t), WAD3);
    }

    function _liveRatio(address user) internal view returns (uint256 r) {
        address pts = points;
        if (pts.code.length == 0) return 0;
        try IPointsAwardable(pts).sacrificeRatioWad(user, PointsSystem.Class.Lender) returns (uint256 rr) {
            r = rr > WAD ? WAD : rr;
        } catch {
            r = 0;
        }
    }

    /// @dev THE touch protocol (spec §1): fold stale epoch, materialize
    ///      pending tithe at the CACHED r, flush points at the cached r,
    ///      re-sync r, re-anchor. Returns the points flush (value units,
    ///      awarded by the Transmuter) and the user's post-touch real debt.
    function _touch(address user, bytes32 asset, bool junior)
        internal
        returns (uint256 ptsFlush, uint256 dReal, bool wasSacrificer)
    {
        TrancheLedger storage t = _tranches[asset][junior];
        UserLedger storage u = _users[user][asset][junior];

        if (u.epoch < t.epoch) {
            // Stale epoch (tranche was wiped): all ledger state folds to
            // zero; the wipe already reset the aggregates, so there is no
            // old contribution to remove.
            u.dRaw = 0;
            u.r = 0;
            u.yPiEntry = t.yPi;
            u.ptsAnchor = t.yPts;
            u.epoch = t.epoch;
        } else {
            uint256 rvt = u.r * u.vt;
            if (rvt != 0) {
                // Materialize pending tithe EXACTLY (raw² units, no
                // division): pending → stored moves the identical
                // quantity, so D is bit-invariant across touches.
                uint256 pend = rvt * (t.yPi - u.yPiEntry);
                if (pend != 0) {
                    u.dRaw += pend;
                    t.storedDRaw += pend;
                    emit TitheAccrued(user, asset, junior, pend);
                }
            }
            wasSacrificer = u.r > 0;
        }

        // Points flush: full yield share, only while the cached r > 0
        // (r=0 stretches stay on the Transmuter's exit-realization path —
        // wiring ruling 2026-08-23).
        if (u.r > 0) {
            ptsFlush = (u.vt * (t.yPts - u.ptsAnchor)) / WAD;
        }
        u.ptsAnchor = t.yPts;

        // Re-sync ratio + re-anchor aggregates (remove old, add new).
        uint256 rNew = _liveRatio(user);
        t.sumRVt = t.sumRVt - u.r * u.vt + rNew * u.vt;
        t.sumQ = t.sumQ - u.r * u.vt * u.yPiEntry + rNew * u.vt * t.yPi;
        u.yPiEntry = t.yPi;
        u.r = rNew;

        dReal = OZMath.mulDiv(u.dRaw, _pi(t), WAD3);
    }

    /// @dev Set the vt mirror to an ABSOLUTE value. Must run post-touch in
    ///      the same tx (anchors fresh: yPiEntry == yPi).
    function _setVt(address user, bytes32 asset, bool junior, uint256 vtNow) internal {
        TrancheLedger storage t = _tranches[asset][junior];
        UserLedger storage u = _users[user][asset][junior];
        uint256 vtBefore = u.vt;
        // Absolute synchronization calls are intentionally idempotent. In
        // particular, Transmuter retains a defensive post-transfer sync after
        // `onTransfer`; an already synchronized balance must not grow history.
        if (vtBefore == vtNow) return;
        _materializePaidYield(user, asset, junior, vtBefore);
        uint256 totalBefore = _historyTotalVt[asset][junior];
        uint256 totalNow = vtNow >= vtBefore ? totalBefore + (vtNow - vtBefore) : totalBefore - (vtBefore - vtNow);

        _writeShareCheckpoint(_userShareHistory[user][asset][junior], vtBefore, vtNow);
        _writeShareCheckpoint(_totalShareHistory[asset][junior], totalBefore, totalNow);
        _historyTotalVt[asset][junior] = totalNow;

        t.sumRVt = t.sumRVt - u.r * u.vt + u.r * vtNow;
        t.sumQ = t.sumQ - u.r * u.vt * u.yPiEntry + u.r * vtNow * u.yPiEntry;
        u.vt = vtNow;
    }

    /// @dev Crystallize all paid-yield ownership earned by `vtBefore` at the
    ///      current index. Accrual remains scaled so fractional native atoms
    ///      survive exits, wipes, transfers, and later re-entry.
    function _materializePaidYield(address user, bytes32 asset, bool junior, uint256 vtBefore) internal {
        PaidYieldTranche storage t = _paidYieldTranches[asset][junior];
        PaidYieldUser storage u = _paidYieldUsers[user][asset][junior];
        (uint256 deltaWhole, uint256 deltaFraction) =
            _subtractSplit(t.indexWhole, t.indexFraction, u.entryWhole, u.entryFraction);
        if (vtBefore != 0 && (deltaWhole != 0 || deltaFraction != 0)) {
            uint256 nativeDelta = OZMath.mulDiv(vtBefore, deltaWhole, 1);
            nativeDelta += OZMath.mulDiv(vtBefore, deltaFraction, PAID_YIELD_SCALE);
            uint256 remainderDelta = mulmod(vtBefore, deltaFraction, PAID_YIELD_SCALE);
            uint256 remainder = u.remainderScaled + remainderDelta;
            if (remainder >= PAID_YIELD_SCALE) {
                remainder -= PAID_YIELD_SCALE;
                nativeDelta += 1;
            }
            u.claimableNative += nativeDelta;
            u.remainderScaled = remainder;
        }
        u.entryWhole = t.indexWhole;
        u.entryFraction = t.indexFraction;
    }

    function _subtractSplit(uint256 aWhole, uint256 aFraction, uint256 bWhole, uint256 bFraction)
        internal
        pure
        returns (uint256 whole, uint256 fraction)
    {
        if (aFraction >= bFraction) {
            whole = aWhole - bWhole;
            fraction = aFraction - bFraction;
        } else {
            whole = aWhole - bWhole - 1;
            fraction = PAID_YIELD_SCALE - bFraction + aFraction;
        }
    }

    function _addSplit(uint256 aWhole, uint256 aFraction, uint256 bWhole, uint256 bFraction)
        internal
        pure
        returns (uint256 whole, uint256 fraction)
    {
        whole = aWhole + bWhole;
        fraction = aFraction + bFraction;
        if (fraction >= PAID_YIELD_SCALE) {
            fraction -= PAID_YIELD_SCALE;
            whole += 1;
        }
    }

    /// @dev O(1) append with same-timestamp coalescing. The old value owns the
    ///      interval ending now; the new value owns time only after now.
    function _writeShareCheckpoint(ShareCheckpoint[] storage history, uint256 oldValue, uint256 newValue) internal {
        uint64 nowTs = uint64(block.timestamp);
        uint256 length = history.length;
        if (length == 0) {
            history.push(ShareCheckpoint(nowTs, newValue, 0));
            return;
        }

        ShareCheckpoint storage last = history[length - 1];
        if (last.timestamp == nowTs) {
            last.value = newValue;
            return;
        }
        uint256 cumulative = last.cumulative + oldValue * (uint256(nowTs) - last.timestamp);
        history.push(ShareCheckpoint(nowTs, newValue, cumulative));
    }

    function _integralAt(ShareCheckpoint[] storage history, uint256 timestamp) internal view returns (uint256) {
        uint256 length = history.length;
        if (length == 0 || timestamp < history[0].timestamp) return 0;

        uint256 low;
        uint256 high = length;
        while (low < high) {
            uint256 mid = (low + high) >> 1;
            if (history[mid].timestamp <= timestamp) low = mid + 1;
            else high = mid;
        }
        ShareCheckpoint storage checkpoint = history[low - 1];
        return checkpoint.cumulative + checkpoint.value * (timestamp - uint256(checkpoint.timestamp));
    }

    /// @dev Debit `dOutRaw` from the user and the aggregate (paired).
    function _debit(address user, bytes32 asset, bool junior, uint256 dOutRaw) internal {
        UserLedger storage u = _users[user][asset][junior];
        TrancheLedger storage t = _tranches[asset][junior];
        uint256 take = dOutRaw > u.dRaw ? u.dRaw : dOutRaw;
        u.dRaw -= take;
        t.storedDRaw = t.storedDRaw > take ? t.storedDRaw - take : 0;
    }

    // -----------------------------------------------------------------
    // Mutating hooks (Transmuter-only)
    // -----------------------------------------------------------------

    /// @notice Record lender yield already allocated upstream to one asset
    ///         tranche. This hook chooses no rate, split, source, maturity,
    ///         grace, or payment route and does not interact with `onYield`.
    /// @dev Each allocation divides independently. Division residue and every
    ///      zero-supply allocation stay explicitly unallocated; neither can be
    ///      inherited by a later entrant.
    function recordPaidLenderYield(bytes32 asset, bool junior, uint256 amountNative) external onlyTransmuter {
        if (amountNative == 0) return;
        PaidYieldTranche storage t = _paidYieldTranches[asset][junior];
        uint256 supply = _historyTotalVt[asset][junior];
        uint256 indexDeltaWhole;
        uint256 indexDeltaFraction;
        uint256 indexedNativeDelta;
        uint256 indexedFractionDelta;
        if (supply != 0) {
            indexDeltaWhole = amountNative / supply;
            uint256 remainderNative = amountNative % supply;
            indexDeltaFraction = OZMath.mulDiv(remainderNative, PAID_YIELD_SCALE, supply);
            (t.indexWhole, t.indexFraction) =
                _addSplit(t.indexWhole, t.indexFraction, indexDeltaWhole, indexDeltaFraction);

            indexedNativeDelta = amountNative - remainderNative;
            indexedNativeDelta += OZMath.mulDiv(indexDeltaFraction, supply, PAID_YIELD_SCALE);
            indexedFractionDelta = mulmod(indexDeltaFraction, supply, PAID_YIELD_SCALE);
            (t.indexedNative, t.indexedFraction) =
                _addSplit(t.indexedNative, t.indexedFraction, indexedNativeDelta, indexedFractionDelta);
        }
        t.totalInputNative += amountNative;
        emit PaidLenderYieldIndexed(
            asset,
            junior,
            amountNative,
            supply,
            indexDeltaWhole,
            indexDeltaFraction,
            indexedNativeDelta,
            indexedFractionDelta
        );
    }

    /// @notice Debit a lender's materialized whole-native paid-yield claim.
    ///         No token is sent; payout activation and routing remain dormant.
    function consumePaidLenderYield(address lender, bytes32 asset, bool junior, uint256 amountNative)
        external
        onlyTransmuter
    {
        UserLedger storage share = _users[lender][asset][junior];
        _materializePaidYield(lender, asset, junior, share.vt);
        PaidYieldUser storage u = _paidYieldUsers[lender][asset][junior];
        if (amountNative > u.claimableNative) {
            revert PaidYieldOverConsumption(amountNative, u.claimableNative);
        }
        u.claimableNative -= amountNative;
        emit PaidLenderYieldConsumed(lender, asset, junior, amountNative);
    }

    /// @notice Yield event: R value credited against supply S. Never on
    ///         losses. O(1); raises ρ for everyone (identity 3).
    function onYield(bytes32 asset, bool junior, uint256 amount, uint256 supply) external onlyTransmuter {
        if (supply == 0 || amount == 0) return;
        TrancheLedger storage t = _tranches[asset][junior];
        uint256 dY = OZMath.mulDiv(amount, WAD, supply);
        t.yPts += dY;
        t.yPi += OZMath.mulDiv(dY, WAD, _pi(t));
    }

    /// @notice Loss event (RULED Option B, spec §6): pari passu — π scales
    ///         by the stake writedown factor k = (T−L)/T so every claim
    ///         component shrinks uniformly; the Transmuter's own
    ///         `total_staked −= L` is unchanged. Full wipe bumps the epoch.
    function onLoss(bytes32 asset, bool junior, uint256 loss, uint256 stakedBefore) external onlyTransmuter {
        if (stakedBefore == 0 || loss == 0) return;
        TrancheLedger storage t = _tranches[asset][junior];
        if (loss >= stakedBefore) {
            // Full wipe: clean epoch reset (claims are 0 at T = 0).
            t.epoch += 1;
            t.pi = WAD;
            t.yPts = 0;
            t.yPi = 0;
            t.sumRVt = 0;
            t.sumQ = 0;
            t.storedDRaw = 0;
            emit TrancheWiped(asset, junior, t.epoch);
        } else {
            uint256 newPi = OZMath.mulDiv(_pi(t), stakedBefore - loss, stakedBefore);
            t.pi = newPi < MIN_PI ? MIN_PI : newPi;
        }
    }

    /// @notice Touch-only hook (enter head, tranche-update gating).
    function onTouch(address user, bytes32 asset, bool junior)
        external
        onlyTransmuter
        returns (uint256 ptsFlush, uint256 dReal, uint256 dCurrent)
    {
        (ptsFlush, dReal,) = _touch(user, asset, junior);
        dCurrent = _D(_tranches[asset][junior]);
    }

    /// @notice Absolute vt-mirror update. MUST follow an `onTouch`-class
    ///         hook in the same tx (anchors fresh).
    function onVtSet(address user, bytes32 asset, bool junior, uint256 vtNow) external onlyTransmuter {
        _setVt(user, asset, junior, vtNow);
    }

    /// @notice Exit `vtExit` shares. Returns the ρ-quoted payment net of
    ///         the pro-rata debt debit (identity 1 keeps ρ invariant),
    ///         structurally capped at `staked` (spec §5 never-overstate).
    function onExit(address user, bytes32 asset, bool junior, uint256 vtExit, uint256 staked, uint256 supply)
        external
        onlyTransmuter
        returns (uint256 payment, uint256 ptsFlush, bool wasSacrificer)
    {
        uint256 dReal;
        (ptsFlush, dReal, wasSacrificer) = _touch(user, asset, junior);
        TrancheLedger storage t = _tranches[asset][junior];
        UserLedger storage u = _users[user][asset][junior];
        if (supply == 0) return (0, ptsFlush, wasSacrificer);

        uint256 gross = OZMath.mulDiv(vtExit, staked + _D(t), supply);
        uint256 dOutReal;
        if (u.dRaw != 0 && u.vt != 0) {
            uint256 exitPart = vtExit >= u.vt ? u.vt : vtExit;
            // ceil in raw units, ceil to real: payment never overstated.
            uint256 dOutRaw = OZMath.mulDiv(u.dRaw, exitPart, u.vt, OZMath.Rounding.Ceil);
            dOutReal = OZMath.mulDiv(dOutRaw, _pi(t), WAD3, OZMath.Rounding.Ceil);
            _debit(user, asset, junior, dOutRaw);
        }
        payment = gross > dOutReal ? gross - dOutReal : 0;
        if (payment > staked) payment = staked; // structural cap
        _setVt(user, asset, junior, vtExit >= u.vt ? 0 : u.vt - vtExit);
    }

    /// @notice Inverse quote: burn shares worth `targetCdt` NET of debt
    ///         (drawForLiquidation / repayUserDebt shape). Shares are
    ///         ceil-rounded so the removed claim ≥ the CDT paid out (ρ
    ///         non-decreasing). Returns ok=false when the user's net
    ///         claim cannot cover `targetCdt` (caller decides: draw
    ///         clamps to the net claim via `netClaim`; repay reverts).
    function onDrawShares(address user, bytes32 asset, bool junior, uint256 targetCdt, uint256 staked, uint256 supply)
        external
        onlyTransmuter
        returns (bool ok, uint256 vtBurn, uint256 netClaim, uint256 ptsFlush, bool wasSacrificer)
    {
        (ptsFlush,, wasSacrificer) = _touch(user, asset, junior);
        TrancheLedger storage t = _tranches[asset][junior];
        UserLedger storage u = _users[user][asset][junior];
        if (supply == 0 || u.vt == 0) return (false, 0, 0, ptsFlush, wasSacrificer);

        uint256 gross = OZMath.mulDiv(u.vt, staked + _D(t), supply);
        uint256 dReal = OZMath.mulDiv(u.dRaw, _pi(t), WAD3);
        netClaim = gross > dReal ? gross - dReal : 0;
        if (netClaim > staked) netClaim = staked; // structural cap
        if (netClaim == 0) return (false, 0, 0, ptsFlush, wasSacrificer);

        if (targetCdt >= netClaim) {
            // Full position: burn everything, net proceeds = netClaim.
            vtBurn = u.vt;
            _debit(user, asset, junior, u.dRaw);
            _setVt(user, asset, junior, 0);
            return (targetCdt == netClaim, vtBurn, netClaim, ptsFlush, wasSacrificer);
        }
        vtBurn = OZMath.mulDiv(targetCdt, u.vt, netClaim, OZMath.Rounding.Ceil);
        if (vtBurn > u.vt) vtBurn = u.vt;
        uint256 dOutRaw = OZMath.mulDiv(u.dRaw, vtBurn, u.vt, OZMath.Rounding.Ceil);
        _debit(user, asset, junior, dOutRaw);
        _setVt(user, asset, junior, u.vt - vtBurn);
        return (true, vtBurn, netClaim, ptsFlush, wasSacrificer);
    }

    /// @notice Ownership transfer: touch both parties, move the vt mirror
    ///         and the debt pro-rata WITH the shares (spec §8 — receiver
    ///         inherits; conservation and ρ untouched).
    function onTransfer(address from, address to, bytes32 asset, bool junior, uint256 vtAmount)
        external
        onlyTransmuter
        returns (uint256 ptsFlushFrom, uint256 ptsFlushTo)
    {
        (ptsFlushFrom,,) = _touch(from, asset, junior);
        (ptsFlushTo,,) = _touch(to, asset, junior);
        UserLedger storage uf = _users[from][asset][junior];
        UserLedger storage ut = _users[to][asset][junior];
        uint256 move = vtAmount >= uf.vt ? uf.vt : vtAmount;
        if (move == 0) return (ptsFlushFrom, ptsFlushTo);
        // Debt follows shares (floor: sender retains the dust — pool-safe).
        uint256 dMove = (uf.dRaw * move) / uf.vt;
        uf.dRaw -= dMove;
        ut.dRaw += dMove;
        _setVt(from, asset, junior, uf.vt - move);
        _setVt(to, asset, junior, ut.vt + move);
    }

    // -----------------------------------------------------------------
    // Views
    // -----------------------------------------------------------------

    /// @notice Preview a lender's paid-yield ownership without mutating its
    ///         checkpoint. `claimableNative` always floors to native atoms.
    function paidLenderYieldOf(address lender, bytes32 asset, bool junior)
        external
        view
        returns (
            uint256 claimableNative,
            uint256 remainderScaled,
            uint256 entryWhole,
            uint256 entryFraction,
            uint256 currentIndexWhole,
            uint256 currentIndexFraction
        )
    {
        PaidYieldTranche storage t = _paidYieldTranches[asset][junior];
        PaidYieldUser storage p = _paidYieldUsers[lender][asset][junior];
        UserLedger storage u = _users[lender][asset][junior];
        currentIndexWhole = t.indexWhole;
        currentIndexFraction = t.indexFraction;
        entryWhole = p.entryWhole;
        entryFraction = p.entryFraction;
        claimableNative = p.claimableNative;
        remainderScaled = p.remainderScaled;
        (uint256 deltaWhole, uint256 deltaFraction) =
            _subtractSplit(currentIndexWhole, currentIndexFraction, entryWhole, entryFraction);
        if (u.vt != 0 && (deltaWhole != 0 || deltaFraction != 0)) {
            claimableNative += OZMath.mulDiv(u.vt, deltaWhole, 1);
            claimableNative += OZMath.mulDiv(u.vt, deltaFraction, PAID_YIELD_SCALE);
            uint256 remainderDelta = mulmod(u.vt, deltaFraction, PAID_YIELD_SCALE);
            remainderScaled += remainderDelta;
            if (remainderScaled >= PAID_YIELD_SCALE) {
                remainderScaled -= PAID_YIELD_SCALE;
                claimableNative += 1;
            }
        }
    }

    /// @notice Exact cumulative allocation conservation for one tranche.
    /// @dev Split values prove the scaled identity without ever multiplying
    ///      the lifetime whole-native input by `PAID_YIELD_SCALE`.
    function paidLenderYieldConservation(bytes32 asset, bool junior)
        external
        view
        returns (
            uint256 inputNative,
            uint256 indexedNative,
            uint256 indexedFraction,
            uint256 unallocatedNative,
            uint256 unallocatedFraction,
            bool conserved
        )
    {
        PaidYieldTranche storage t = _paidYieldTranches[asset][junior];
        inputNative = t.totalInputNative;
        indexedNative = t.indexedNative;
        indexedFraction = t.indexedFraction;
        (unallocatedNative, unallocatedFraction) = _subtractSplit(inputNative, 0, indexedNative, indexedFraction);
        (uint256 sumNative, uint256 sumFraction) =
            _addSplit(indexedNative, indexedFraction, unallocatedNative, unallocatedFraction);
        conserved = sumNative == inputNative && sumFraction == 0;
    }

    function paidLenderYieldIndex(bytes32 asset, bool junior) external view returns (uint256 whole, uint256 fraction) {
        PaidYieldTranche storage t = _paidYieldTranches[asset][junior];
        return (t.indexWhole, t.indexFraction);
    }

    /// @notice Total outstanding tithe D for a tranche (value units).
    function currentD(bytes32 asset, bool junior) external view returns (uint256) {
        return _D(_tranches[asset][junior]);
    }

    /// @notice ρ numerator (T + D) given the caller-supplied staked. The
    ///         Transmuter passes its live `total_staked`.
    function rhoNumerator(bytes32 asset, bool junior, uint256 staked) external view returns (uint256) {
        return staked + _D(_tranches[asset][junior]);
    }

    /// @notice A user's claim = vt·ρ − d (zero-floored), the amount a full
    ///         exit pays right now. `staked`/`supply` are caller-supplied.
    function claimOf(address user, bytes32 asset, bool junior, uint256 staked, uint256 supply)
        public
        view
        returns (uint256 claim, uint256 dReal)
    {
        TrancheLedger storage t = _tranches[asset][junior];
        UserLedger storage u = _users[user][asset][junior];
        if (supply == 0 || u.vt == 0) return (0, 0);
        uint256 pi_ = _pi(t);
        uint256 pendRaw;
        if (u.epoch == t.epoch && u.r != 0) {
            pendRaw = u.r * u.vt * (t.yPi - u.yPiEntry);
        }
        if (u.epoch == t.epoch) {
            dReal = OZMath.mulDiv(u.dRaw + pendRaw, pi_, WAD3);
        }
        uint256 gross = OZMath.mulDiv(u.vt, staked + _D(t), supply);
        claim = gross > dReal ? gross - dReal : 0;
        if (claim > staked) claim = staked;
    }

    /// @notice Ledger-side mirror + cached ratio (debug/preview surface).
    function userLedger(address user, bytes32 asset, bool junior)
        external
        view
        returns (uint256 vt, uint256 r, uint256 dRaw, uint64 epoch)
    {
        UserLedger storage u = _users[user][asset][junior];
        return (u.vt, u.r, u.dRaw, u.epoch);
    }

    /// @notice Tranche accumulators (debug/invariant surface).
    function trancheLedger(bytes32 asset, bool junior)
        external
        view
        returns (uint256 yPts, uint256 yPi, uint256 pi_, uint64 epoch, uint256 sumRVt, uint256 sumQ, uint256 storedDRaw)
    {
        TrancheLedger storage t = _tranches[asset][junior];
        return (t.yPts, t.yPi, _pi(t), t.epoch, t.sumRVt, t.sumQ, t.storedDRaw);
    }

    /// @notice Exact tranche share-time over a closed historical interval.
    ///         Endpoint lookup is O(log checkpoints); no holder iteration.
    function totalShareSeconds(bytes32 asset, bool junior, uint256 start, uint256 end) external view returns (uint256) {
        if (start > end || end > block.timestamp) {
            revert InvalidHistoryWindow(start, end, block.timestamp);
        }
        ShareCheckpoint[] storage history = _totalShareHistory[asset][junior];
        return _integralAt(history, end) - _integralAt(history, start);
    }

    /// @notice Exact user share-time over a closed historical interval. A user
    ///         that fully exits keeps all prior history, while a late entrant
    ///         receives no ownership of time before its first mint.
    function userShareSeconds(address user, bytes32 asset, bool junior, uint256 start, uint256 end)
        external
        view
        returns (uint256)
    {
        if (start > end || end > block.timestamp) {
            revert InvalidHistoryWindow(start, end, block.timestamp);
        }
        ShareCheckpoint[] storage history = _userShareHistory[user][asset][junior];
        return _integralAt(history, end) - _integralAt(history, start);
    }

    /// @notice Current neutral history mirrors, exposed for synchronization
    ///         conformance against the Transmuter's authoritative balances.
    function historyBalances(address user, bytes32 asset, bool junior)
        external
        view
        returns (uint256 userVt, uint256 totalVt)
    {
        userVt = _users[user][asset][junior].vt;
        totalVt = _historyTotalVt[asset][junior];
    }

    function totalShareCheckpointCount(bytes32 asset, bool junior) external view returns (uint256) {
        return _totalShareHistory[asset][junior].length;
    }

    function userShareCheckpointCount(address user, bytes32 asset, bool junior) external view returns (uint256) {
        return _userShareHistory[user][asset][junior].length;
    }
}
