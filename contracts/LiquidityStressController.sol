// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IAvoidanceRateSource} from "./interfaces/IAvoidanceRateSource.sol";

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

/// @title  LiquidityStressController
/// @notice PORT-ONLY. Undeployed-debt surcharge and the shared lender-
///         illiquidity gate (docs/POINTS-ALLOCATION-RESEARCH.md §5–§7, owner
///         rulings R13c/R14/R15, 2026-10-03, on branch
///         claude/clever-davinci-twexno).
///
///         Gate (R10/R14): `stressed` ⇔ Transmuter utilization ≥ U_GATE AND a
///         redemption shortfall in the last SHORTFALL_WINDOW_S. Utilization
///         alone over-reads recallable deployment; a shortfall proves a
///         recall was tried and failed (a FAIL cannot be faked, board T6).
///         The acquisition-points contract reads the SAME gate.
///
///         Ordering (R15 — points before rates): the surcharge only grows
///         once the gate has been open for POINTS_LEAD_S. Inside that lead
///         the gate is open and acquisition points accrue, but rates do not
///         move yet — lenders who value points can enter before lenders who
///         value rates.
///
///         Surcharge (R13c — separate from phi tripping, never edits vault
///         ranks): grows at `K_P × (util − U_GATE)` per day while stressed
///         and past the lead; decays at `K_DOWN × s` per day once released.
///         Release (F-3) = no shortfall for SHORTFALL_WINDOW_S AND
///         util < U_RELEASE. Capped at S_MAX, deliberately high (the Aave/Kelp
///         lesson: a low ceiling is what strands lenders).
///
///         Charging: this contract IS the Cdp's `IAvoidanceRateSource`. It
///         returns `base.avoidanceRate() + surcharge`. The Cdp already applies
///         that destination only to UNDEPLOYED debt (CS-1 zero-rates covered
///         principal), so deployed carry debt is untouched and the Cdp needs
///         no code change. The Cdp's own clamp (maxAdaptiveRate) and smoothing
///         still apply on top.
///
///         State integrates lazily: `poke()` (permissionless, idempotent per
///         block) checkpoints; the view extrapolates from the last checkpoint
///         under the CURRENT gate reading. Poke on every redemption/keeper
///         tick for accuracy.
///
///         All OWNER_TBD_* values are placeholders pending simulation.
contract LiquidityStressController is IAvoidanceRateSource {
    uint256 public constant WAD = 1e18;
    uint256 public constant DAY = 1 days;

    /// @notice Utilization at/above which the gate can open. Rust's ~90%.
    uint256 public constant U_GATE_WAD = 0.90e18;
    /// @notice Utilization below which (with no recent shortfall) the gate releases.
    uint256 public constant OWNER_TBD_U_RELEASE_WAD = 0.85e18;
    /// @notice A shortfall older than this no longer counts.
    uint256 public constant OWNER_TBD_SHORTFALL_WINDOW_S = 3 days;
    /// @notice Points-first lead: surcharge frozen this long after the gate opens.
    uint256 public constant OWNER_TBD_POINTS_LEAD_S = 2 days;
    /// @notice Surcharge growth per day per unit of excess utilization (WAD).
    ///         1e18 ⇒ at 100% util (excess 0.10) the surcharge rises 10%/yr per day.
    uint256 public constant OWNER_TBD_K_P_WAD = 1e18;
    /// @notice Proportional decay per day once released (WAD). 0.2 ⇒ −20%/day.
    uint256 public constant OWNER_TBD_K_DOWN_WAD = 0.2e18;
    /// @notice Hard cap on the surcharge (annual rate, WAD).
    uint256 public constant OWNER_TBD_S_MAX_WAD = 1e18;

    IAvoidanceRateSource public immutable base;
    ITransmuterUtilizationView public immutable transmuter;
    IRedemptionShortfallView public immutable redemptionEngine;

    uint256 public surchargeWad;
    uint64 public lastUpdate;
    /// @notice Start of the current continuous stressed stretch; 0 when released.
    uint64 public gateOpenedAt;

    event Poked(bool stressed, uint256 utilWad, uint256 surchargeWad, uint64 gateOpenedAt);

    error ZeroAddress();

    constructor(address base_, address transmuter_, address redemptionEngine_) {
        if (base_ == address(0) || transmuter_ == address(0) || redemptionEngine_ == address(0)) {
            revert ZeroAddress();
        }
        base = IAvoidanceRateSource(base_);
        transmuter = ITransmuterUtilizationView(transmuter_);
        redemptionEngine = IRedemptionShortfallView(redemptionEngine_);
        lastUpdate = uint64(block.timestamp);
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

    /// @notice The shared lender-illiquidity gate (surcharge + acquisition).
    function stressed() public view returns (bool) {
        return utilizationWad() >= U_GATE_WAD && _recentShortfall();
    }

    /// @notice Release condition: no recent shortfall AND util below release.
    function released() public view returns (bool) {
        return !_recentShortfall() && utilizationWad() < OWNER_TBD_U_RELEASE_WAD;
    }

    // -----------------------------------------------------------------
    // Surcharge
    // -----------------------------------------------------------------

    /// @notice Checkpoint the surcharge state. Permissionless.
    function poke() external returns (uint256 s) {
        bool st = stressed();
        uint64 opened = gateOpenedAt;
        (s, opened) = _project(st, opened);
        surchargeWad = s;
        gateOpenedAt = opened;
        lastUpdate = uint64(block.timestamp);
        emit Poked(st, utilizationWad(), s, opened);
    }

    /// @notice Current surcharge (annual rate, WAD), extrapolated from the
    ///         last checkpoint under the current gate reading.
    function currentSurcharge() public view returns (uint256 s) {
        (s,) = _project(stressed(), gateOpenedAt);
    }

    /// @inheritdoc IAvoidanceRateSource
    /// @dev Undeployed-debt destination for the Cdp = base avoidance + surcharge.
    function avoidanceRate() external view returns (uint256) {
        return base.avoidanceRate() + currentSurcharge();
    }

    function _project(bool st, uint64 opened) internal view returns (uint256 s, uint64 openedOut) {
        s = surchargeWad;
        openedOut = opened;
        uint256 from = lastUpdate;
        uint256 nowTs = block.timestamp;
        if (nowTs <= from) return (s, openedOut);

        if (st) {
            if (openedOut == 0) openedOut = uint64(from);
            uint256 growFrom = uint256(openedOut) + OWNER_TBD_POINTS_LEAD_S;
            if (growFrom < from) growFrom = from;
            if (nowTs > growFrom) {
                uint256 u = utilizationWad();
                uint256 excess = u > U_GATE_WAD ? u - U_GATE_WAD : 0;
                uint256 dt = nowTs - growFrom;
                s += (OWNER_TBD_K_P_WAD * excess / WAD) * dt / DAY;
                if (s > OWNER_TBD_S_MAX_WAD) s = OWNER_TBD_S_MAX_WAD;
            }
        } else {
            // Gate closed. Only decay once fully released; between "closed"
            // and "released" (e.g. shortfall still recent, util dipped) the
            // surcharge holds.
            if (released() && s != 0) {
                // Decay starts no earlier than the moment the last shortfall
                // aged out — before that the state was "held", even if no one
                // checkpointed it.
                uint256 decayFrom = from;
                uint64 sfAt = redemptionEngine.lastShortfallAt();
                if (sfAt != 0) {
                    uint256 expiry = uint256(sfAt) + OWNER_TBD_SHORTFALL_WINDOW_S;
                    if (expiry > decayFrom) decayFrom = expiry;
                }
                if (nowTs > decayFrom) {
                    uint256 cut = (s * OWNER_TBD_K_DOWN_WAD / WAD) * (nowTs - decayFrom) / DAY;
                    s = cut >= s ? 0 : s - cut;
                }
            }
            if (released()) openedOut = 0;
        }
    }
}
