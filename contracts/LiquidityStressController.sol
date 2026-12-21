// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Transmuter utilization read (1 − paired / TVL), CDT-value units.
interface ITransmuterUtilizationView {
    function vaultInfoForAcquisition()
        external
        view
        returns (uint256 totalDepositValue, uint256 pairedAssetBalance);
}

/// @notice Redemption-shortfall read: the last time ANY vault under-served a
///         redemption assignment (`got < requested`), phi-eligible or not.
interface IRedemptionShortfallView {
    function lastShortfallAt() external view returns (uint64);
}

/// @notice Optional acquisition-points read: when the current stressed
///         stretch's points bucket filled (0 = not yet).
interface IAcquisitionCapView {
    function capReachedAt() external view returns (uint64);
}

/// @notice The Cdp's read of the cumulative surcharge index.
interface ILiquidityStressIndex {
    /// @notice Advance state to now and return the cumulative surcharge
    ///         integral ∫ s dt (annual-rate WAD × seconds).
    function checkpoint() external returns (uint256 cumulativeWadSeconds);
    /// @notice The same value projected to now without writing.
    function cumulativeNow() external view returns (uint256 cumulativeWadSeconds);
}

/// @title  LiquidityStressController
/// @notice PORT-ONLY. Undeployed-debt surcharge + the shared lender-
///         illiquidity gate (docs/POINTS-ALLOCATION-RESEARCH.md §5–§8, owner
///         rulings R13c/R14/R15/R16, 2026-10-03, on claude/clever-davinci-twexno).
///
///         Gate (R10/R14): `stressed` ⇔ Transmuter util ≥ U_GATE AND a
///         redemption shortfall within SHORTFALL_WINDOW_S. Either condition
///         can arrive second. The gate's open time is the first time a
///         checkpoint observes both, and the Cdp checkpoints on every accrual,
///         so detection follows any borrower action, keeper poke, or
///         redemption-driven accrual.
///
///         Ordering (R15/R16): points first. The surcharge stays frozen until
///         the acquisition bucket for the stretch is FULL, or MAX_POINTS_LEAD_S
///         (2 days) after the gate opened, whichever comes first. Without a
///         wired acquisition contract the 2-day maximum applies.
///
///         Surcharge (R13c — separate from phi tripping): grows at
///         `K_P × (util − U_GATE)` per day while stressed and past the lead,
///         up to S_MAX. Holds while the gate is closed but not released;
///         decays at `K_DOWN × s0` per day (linear in the level at release)
///         once released = no shortfall for the window AND util < U_RELEASE.
///
///         Charging (R16 — no lag): the Cdp does NOT read this as a rate
///         destination (segment rates are snapshotted at borrow time and
///         smoothed, so a destination would only reach NEW debt, late).
///         Instead the Cdp charges `uncoveredPrincipal × Δcumulative / YEAR`
///         at every accrual, on top of segment interest. Existing undeployed
///         debt pays the surcharge from the second it exists; deployed
///         (covered) principal never pays it.
///
///         All OWNER_TBD_* values are placeholders pending simulation.
///         `S_MAX_WAD` is ruled (30 points). The ruled trigger (unpaid exit
///         claims), schedule and no points-first lead are NOT built here:
///         they need the exit queue (board Q240, Q242).
contract LiquidityStressController is ILiquidityStressIndex {
    uint256 public constant WAD = 1e18;
    uint256 public constant DAY = 1 days;

    uint256 public constant U_GATE_WAD = 0.90e18;
    uint256 public constant OWNER_TBD_U_RELEASE_WAD = 0.85e18;
    uint256 public constant OWNER_TBD_SHORTFALL_WINDOW_S = 3 days;
    /// @notice Maximum points-first lead; it ends earlier if the acquisition bucket fills.
    uint256 public constant MAX_POINTS_LEAD_S = 2 days;
    /// @notice Surcharge growth per day per unit of excess utilization (WAD).
    uint256 public constant OWNER_TBD_K_P_WAD = 1e18;
    /// @notice Linear decay per day, as a fraction of the level at release (WAD).
    uint256 public constant OWNER_TBD_K_DOWN_WAD = 0.2e18;
    /// @notice Cap of the surcharge: 30 points a year (owner ruling 2026-12-18,
    ///         board Q227). It replaces the placeholder of 100 %.
    uint256 public constant S_MAX_WAD = 0.30e18;

    ITransmuterUtilizationView public immutable transmuter;
    IRedemptionShortfallView public immutable redemptionEngine;
    address public immutable deployer;
    IAcquisitionCapView public acquisition;

    uint256 public surchargeWad;
    uint256 public cumulativeWadSeconds;
    uint64 public lastUpdate;
    uint64 public gateOpenedAt;

    event Checkpointed(bool stressed, uint256 surchargeWad, uint256 cumulativeWadSeconds, uint64 gateOpenedAt);
    event AcquisitionSet(address acquisition);

    error ZeroAddress();
    error NotDeployer();
    error AlreadySet();

    constructor(address transmuter_, address redemptionEngine_) {
        if (transmuter_ == address(0) || redemptionEngine_ == address(0)) revert ZeroAddress();
        transmuter = ITransmuterUtilizationView(transmuter_);
        redemptionEngine = IRedemptionShortfallView(redemptionEngine_);
        deployer = msg.sender;
        lastUpdate = uint64(block.timestamp);
    }

    /// @notice SET-ONCE, deployer-only: the acquisition contract whose
    ///         bucket-full time can end the points-first lead early.
    function setAcquisition(address acquisition_) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (address(acquisition) != address(0)) revert AlreadySet();
        if (acquisition_ == address(0)) revert ZeroAddress();
        acquisition = IAcquisitionCapView(acquisition_);
        emit AcquisitionSet(acquisition_);
    }

    // -----------------------------------------------------------------
    // Signal
    // -----------------------------------------------------------------

    function utilizationWad() public view returns (uint256) {
        (uint256 tvl, uint256 paired) = transmuter.vaultInfoForAcquisition();
        if (tvl == 0 || paired >= tvl) return 0;
        return WAD - (paired * WAD) / tvl;
    }

    function _recentShortfall() internal view returns (bool) {
        uint64 at = redemptionEngine.lastShortfallAt();
        return at != 0 && block.timestamp - at <= OWNER_TBD_SHORTFALL_WINDOW_S;
    }

    function stressed() public view returns (bool) {
        return utilizationWad() >= U_GATE_WAD && _recentShortfall();
    }

    function released() public view returns (bool) {
        return !_recentShortfall() && utilizationWad() < OWNER_TBD_U_RELEASE_WAD;
    }

    /// @notice When the surcharge may start growing for the current stretch.
    function leadEndsAt(uint64 opened) public view returns (uint256 t) {
        t = uint256(opened) + MAX_POINTS_LEAD_S;
        IAcquisitionCapView acq = acquisition;
        if (address(acq) != address(0)) {
            try acq.capReachedAt() returns (uint64 capAt) {
                if (capAt != 0 && capAt >= opened && capAt < t) t = capAt;
            } catch {}
        }
    }

    // -----------------------------------------------------------------
    // State
    // -----------------------------------------------------------------

    /// @inheritdoc ILiquidityStressIndex
    function checkpoint() external returns (uint256) {
        (uint256 s, uint256 cum, uint64 opened) = _project();
        surchargeWad = s;
        cumulativeWadSeconds = cum;
        gateOpenedAt = opened;
        lastUpdate = uint64(block.timestamp);
        emit Checkpointed(opened != 0, s, cum, opened);
        return cum;
    }

    /// @inheritdoc ILiquidityStressIndex
    function cumulativeNow() external view returns (uint256 cum) {
        (, cum,) = _project();
    }

    function currentSurcharge() external view returns (uint256 s) {
        (s,,) = _project();
    }

    /// @dev Advance (s, ∫s dt, gateOpenedAt) from lastUpdate to now under
    ///      the CURRENT gate reading (piecewise: constant, then linear grow
    ///      or linear decay). Each piece is integrated exactly.
    function _project() internal view returns (uint256 s, uint256 cum, uint64 opened) {
        s = surchargeWad;
        cum = cumulativeWadSeconds;
        opened = gateOpenedAt;
        uint256 from = lastUpdate;
        uint256 nowTs = block.timestamp;
        bool isStressed = stressed();
        // Gate first observed now ⇒ the lead starts now (conservative: never
        // shortens the points-first window). Done BEFORE the zero-elapsed
        // return so a same-block observation still stamps the open time.
        if (isStressed && opened == 0) opened = uint64(nowTs);
        if (nowTs <= from) return (s, cum, opened);

        if (isStressed) {
            uint256 growFrom = leadEndsAt(opened);
            if (growFrom < from) growFrom = from;
            if (growFrom >= nowTs) {
                cum += s * (nowTs - from);
            } else {
                cum += s * (growFrom - from);
                uint256 u = utilizationWad();
                uint256 perDay = u > U_GATE_WAD ? OWNER_TBD_K_P_WAD * (u - U_GATE_WAD) / WAD : 0;
                uint256 dt = nowTs - growFrom;
                uint256 sEnd = s + perDay * dt / DAY;
                if (sEnd > S_MAX_WAD && perDay > 0) {
                    uint256 tCap = (S_MAX_WAD - s) * DAY / perDay; // s < S_MAX here
                    cum += (s + S_MAX_WAD) * tCap / 2 + S_MAX_WAD * (dt - tCap);
                    sEnd = S_MAX_WAD;
                } else {
                    cum += (s + sEnd) * dt / 2;
                }
                s = sEnd;
            }
        } else if (released()) {
            uint256 decayFrom = from;
            uint64 sfAt = redemptionEngine.lastShortfallAt();
            if (sfAt != 0 && uint256(sfAt) + OWNER_TBD_SHORTFALL_WINDOW_S > decayFrom) {
                decayFrom = uint256(sfAt) + OWNER_TBD_SHORTFALL_WINDOW_S;
            }
            if (decayFrom > nowTs) decayFrom = nowTs;
            cum += s * (decayFrom - from);
            if (s != 0 && nowTs > decayFrom) {
                uint256 perDay = s * OWNER_TBD_K_DOWN_WAD / WAD;
                uint256 dt = nowTs - decayFrom;
                uint256 drop = perDay * dt / DAY;
                if (drop >= s) {
                    uint256 tZero = s * DAY / perDay;
                    cum += s * tZero / 2;
                    s = 0;
                } else {
                    uint256 sEnd = s - drop;
                    cum += (s + sEnd) * dt / 2;
                    s = sEnd;
                }
            }
            opened = 0;
        } else {
            // Closed but not released: hold the level.
            cum += s * (nowTs - from);
        }
    }
}
