// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ICapController} from "./interfaces/ICapController.sol";

/// @title  CapController
/// @notice Observes CDT external ratio via hourly TWAP and ratchets a cap
///         upward using a PD control law. The cap is monotonically non-decreasing.
contract CapController is ICapController {
    // =====================================================================
    // Constants
    // =====================================================================

    uint256 internal constant RING_SIZE = 4320;          // 180d × 24h
    uint256 internal constant FAST_WINDOW = 30 days;
    uint256 internal constant BASELINE_WINDOW = 180 days;
    uint256 internal constant MIN_PROTOCOL_AGE = 180 days;
    uint256 internal constant MIN_EXTERNAL_THRESHOLD = 1e17;  // 10% in 1e18 scale
    uint256 internal constant UPDATE_INTERVAL_MIN = 3600;     // 1 hour
    uint256 internal constant MAX_TIME_ELAPSED = 7 days;      // manipulation guard

    uint256 internal constant LEVEL_SPEED = 1e18;             // 100%/yr
    uint256 internal constant DERIVATIVE_MULT = 1e18;         // 1x
    uint256 internal constant WEEKLY_CAP = 5e16;              // 5pp
    uint256 internal constant SECONDS_PER_YEAR = 31_536_000;
    uint256 internal constant SECONDS_PER_WEEK = 604_800;
    uint256 internal constant DECIMAL_FRACTIONAL = 1e18;

    // =====================================================================
    // Storage
    // =====================================================================

    /// @notice Observation stores timestamp and cumulative ratio/cap values.
    struct Observation {
        uint64  timestamp;               // Unix epoch seconds
        uint96  cumulativeExternalRatio; // Σ(externalRatio * elapsed), 1e18·seconds
        uint96  cumulativeCap;           // Σ(cap * elapsed), 1e18·seconds
    }

    /// @notice Ring buffer of observations; indexed by (head ± offset) % RING_SIZE.
    mapping(uint256 => Observation) internal _ring;

    /// @notice Index of the most-recent written observation.
    uint256 public head;

    /// @notice Count of valid observations; saturates at RING_SIZE.
    uint256 public count;

    /// @notice Current cap value in 1e18 units (0 = 0%, 1e18 = 100%).
    uint256 public currentCap;

    /// @notice Timestamp of the most recent observation write.
    uint256 public lastUpdateTimestamp;

    /// @notice Deployment timestamp; used for MIN_PROTOCOL_AGE gate.
    uint256 public immutable deployTimestamp;

    /// @notice Only this address can call updateOnSwap.
    address public immutable transmuter;

    /// @notice One-way latch set when age, history, and external-ratio gates first pass.
    bool public isActivated;

    // =====================================================================
    // Events
    // =====================================================================

    event CapUpdated(
        uint256 indexed timestamp,
        uint256 oldCap,
        uint256 newCap,
        uint256 externalRatioFastTWAP,
        uint256 externalRatioBaselineTWAP
    );

    event MechanismActivated(
        uint256 indexed timestamp,
        uint256 externalRatioAtActivation
    );

    event ObservationRecorded(
        uint256 indexed timestamp,
        uint256 externalRatio,
        uint256 cap
    );

    // =====================================================================
    // Errors
    // =====================================================================

    error NotTransmuter(address caller);
    error ZeroAddress();

    // =====================================================================
    // Constructor
    // =====================================================================

    constructor(address transmuter_) {
        if (transmuter_ == address(0)) revert ZeroAddress();
        transmuter = transmuter_;
        deployTimestamp = block.timestamp;
        currentCap = 0;
        lastUpdateTimestamp = block.timestamp;
    }

    // =====================================================================
    // External Functions
    // =====================================================================

    /// @notice Called by Transmuter after every swap. Updates the hourly
    ///         observation and evaluates the PD control law.
    function updateOnSwap(uint256 cdtInTransmuter, uint256 totalCdtSupply) external override {
        if (msg.sender != transmuter) revert NotTransmuter(msg.sender);

        // Guard: zero supply is undefined state
        if (totalCdtSupply == 0) return;

        // Compute external ratio: (totalSupply - cdtInTransmuter) / totalSupply
        uint256 externalAmt = totalCdtSupply > cdtInTransmuter
            ? totalCdtSupply - cdtInTransmuter
            : 0;
        uint256 externalRatio = (externalAmt * DECIMAL_FRACTIONAL) / totalCdtSupply;

        uint64 nowTs = uint64(block.timestamp);

        // Bucket dedup: skip if still in same 1-hour bucket
        if (count > 0) {
            Observation storage last = _ring[head];
            if (uint256(last.timestamp) / UPDATE_INTERVAL_MIN
                == uint256(nowTs) / UPDATE_INTERVAL_MIN) {
                return;  // same hour bucket, no SSTORE
            }
        }

        // Capture the previous update timestamp BEFORE _writeObservation runs:
        // it sets `lastUpdateTimestamp = nowTs`, so reading it afterward inside
        // _evaluateControlLaw would make `elapsed` always 0 and freeze the cap at 0.
        uint256 prevUpdateTs = lastUpdateTimestamp;

        // Advance to next observation slot
        _writeObservation(externalRatio, nowTs);

        // Evaluate control law over the interval since the prior observation
        _evaluateControlLaw(nowTs, prevUpdateTs);
    }

    /// @notice Returns current cap (0-1e18 scale).
    function getCurrentCap() external view override returns (uint256) {
        return currentCap;
    }

    /// @notice Returns the CDT-side allocation equivalent of the cap.
    function getCdtSideAllocation() external view override returns (uint256) {
        return currentCap;  // cap IS the allocation fraction
    }

    /// @notice Full state snapshot.
    function getStateView() external view override returns (
        uint256 _currentCap,
        uint256 _fastTWAP,
        uint256 _baselineTWAP,
        uint256 _lastUpdate,
        bool _activated
    ) {
        uint64 nowTs = uint64(block.timestamp);
        _currentCap = currentCap;
        _fastTWAP = count >= _windowSlots(FAST_WINDOW) ? _twap(FAST_WINDOW, nowTs) : 0;
        _baselineTWAP = count >= _windowSlots(BASELINE_WINDOW) ? _twap(BASELINE_WINDOW, nowTs) : 0;
        _lastUpdate = lastUpdateTimestamp;
        _activated = isActivated;
    }

    // =====================================================================
    // Internal Functions
    // =====================================================================

    /// @notice Write a new observation to the ring buffer.
    function _writeObservation(uint256 externalRatio, uint64 nowTs) internal {
        uint256 newHead;
        uint96 newCumExtRatio;
        uint96 newCumCap;

        if (count == 0) {
            // First observation
            newHead = 0;
            newCumExtRatio = 0;
            newCumCap = 0;
        } else {
            // Advance head
            newHead = (head + 1) % RING_SIZE;
            Observation storage prev = _ring[head];
            uint256 elapsed = uint256(nowTs) - uint256(prev.timestamp);

            // Cumulative: prev + externalRatio * elapsed (in 1e18*seconds units, no premature division).
            // We accumulate in raw units and divide only once in _twap to minimize precision loss.
            uint256 extRatioDelta = externalRatio * elapsed;
            uint256 capDelta = currentCap * elapsed;

            newCumExtRatio = uint96(
                uint256(prev.cumulativeExternalRatio) + extRatioDelta
            );
            newCumCap = uint96(
                uint256(prev.cumulativeCap) + capDelta
            );
        }

        _ring[newHead] = Observation({
            timestamp: nowTs,
            cumulativeExternalRatio: newCumExtRatio,
            cumulativeCap: newCumCap
        });

        head = newHead;
        if (count < RING_SIZE) {
            count += 1;
        }
        lastUpdateTimestamp = uint256(nowTs);

        emit ObservationRecorded(uint256(nowTs), externalRatio, currentCap);
    }

    /// @notice Evaluate the PD control law and update the cap.
    function _evaluateControlLaw(uint64 nowTs, uint256 prevUpdateTs) internal {
        // Activation gate: protocol must be at least MIN_PROTOCOL_AGE old
        if (uint256(nowTs) < deployTimestamp + MIN_PROTOCOL_AGE) return;

        // Need enough observations for baseline window
        if (count < _windowSlots(BASELINE_WINDOW)) return;

        uint256 baselineTWAP = _twap(BASELINE_WINDOW, nowTs);
        uint256 fastTWAP = _twap(FAST_WINDOW, nowTs);

        // The ratio threshold gates first activation only. Once activated the
        // controller keeps evaluating its monotone ratchet even if the ratio falls.
        if (!isActivated) {
            if (baselineTWAP < MIN_EXTERNAL_THRESHOLD) return;
            isActivated = true;
            emit MechanismActivated(uint256(nowTs), baselineTWAP);
        }

        uint256 cap = currentCap;
        uint256 target = (baselineTWAP * LEVEL_SPEED) / DECIMAL_FRACTIONAL;
        uint256 gap = target > cap ? target - cap : 0;

        // Control terms (annualized)
        uint256 levelTerm = (gap * LEVEL_SPEED) / DECIMAL_FRACTIONAL;
        uint256 derivTerm = fastTWAP > baselineTWAP
            ? ((fastTWAP - baselineTWAP) * DERIVATIVE_MULT) / DECIMAL_FRACTIONAL
            : 0;
        uint256 rateOfChange = levelTerm + derivTerm;

        // Time elapsed since the prior observation (bounded to prevent manipulation).
        // Uses the pre-write timestamp captured in updateOnSwap; reading the live
        // `lastUpdateTimestamp` here would always equal nowTs (just set by
        // _writeObservation) and force elapsed == 0, freezing the cap.
        uint256 elapsed = uint256(nowTs) > prevUpdateTs
            ? uint256(nowTs) - prevUpdateTs
            : 0;
        if (elapsed > MAX_TIME_ELAPSED) elapsed = MAX_TIME_ELAPSED;

        // Cap delta over this period
        uint256 capDelta = (rateOfChange * elapsed) / SECONDS_PER_YEAR;

        // Weekly safety rail
        uint256 weeklyLimit = (WEEKLY_CAP * elapsed) / SECONDS_PER_WEEK;
        if (capDelta > weeklyLimit) capDelta = weeklyLimit;

        // Monotone ratchet (never decrease)
        uint256 newCap = cap + capDelta;
        if (newCap > DECIMAL_FRACTIONAL) newCap = DECIMAL_FRACTIONAL;

        if (newCap != cap) {
            uint256 oldCap = cap;
            currentCap = newCap;
            emit CapUpdated(uint256(nowTs), oldCap, newCap, fastTWAP, baselineTWAP);
        }
    }

    /// @notice Compute TWAP over a window. Uses cumulative difference for O(1).
    function _twap(uint256 windowSeconds, uint64 nowTs) internal view returns (uint256) {
        if (count == 0) return 0;

        uint256 n = _windowSlots(windowSeconds);
        if (n > count) n = count;
        if (n == 0) return 0;

        Observation storage newest = _ring[head];
        uint256 tailIdx = (head + RING_SIZE - (n - 1)) % RING_SIZE;
        Observation storage oldest = _ring[tailIdx];

        // Total elapsed for the window
        uint256 totalElapsed;
        if (n == 1) {
            totalElapsed = uint256(nowTs) - uint256(oldest.timestamp);
        } else {
            totalElapsed = uint256(newest.timestamp) - uint256(oldest.timestamp);
        }
        if (totalElapsed == 0) return 0;

        // Cumulative difference: cum[head] - cum[tail]
        uint256 cumDiff = uint256(newest.cumulativeExternalRatio)
                          - uint256(oldest.cumulativeExternalRatio);

        // TWAP = cumDiff (in 1e18*seconds) / totalElapsed (in seconds) = result in 1e18
        return cumDiff / totalElapsed;
    }

    /// @notice Convert window seconds to number of observation slots.
    function _windowSlots(uint256 windowSeconds) internal pure returns (uint256) {
        return windowSeconds / UPDATE_INTERVAL_MIN;
    }
}
