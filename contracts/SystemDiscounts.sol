// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {MembraneAccessControl} from "./lib/AccessControl.sol";
import {MembraneConstants} from "./lib/Constants.sol";

/// @title  SystemDiscounts
/// @notice User-discount oracle. Consumed by CDP `borrowRate(positionOwner)` to
///         compute a per-position interest reduction.
///
///         POLICY (post Phase O Stream 7): MBRN holding/staking no longer
///         entitles a user to a borrow-rate discount. The prior linear
///         MBRN-supply curve (OQ#4 resolution) is removed. The remaining
///         discount surface is a single owner-governed timed window —
///         active for every user during `[startTime, endTime]`, otherwise
///         zero. There is no per-user discount path; static-discount
///         overrides were removed earlier in Phase O Stream 3.D.
///
/// @dev    OQ#6 (`SetDiscountPeriod` time unit) — confirmed
///         `specs/OPEN_QUESTIONS.md:148-158`: the Solidity port multiplies
///         `durationHours * 3600` (the docstring's intent) NOT `* 60` (the
///         Rust bug at `contracts.rs:330`). The function parameter is named
///         `durationHours` to make the unit unambiguous.
///
///         No `_checkInvariants` defensive runtime call — invariants are
///         maintained by the function-local revert paths (caps validated at
///         every config-write callsite). Per the master plan, organs without
///         vault-rate assurance skip the always-on assertion.
contract SystemDiscounts is MembraneAccessControl, ReentrancyGuard {
    // -----------------------------------------------------------------
    // State
    // -----------------------------------------------------------------

    // REMEDIATION (Phase O Stream 3.D). The per-user static-discount
    // override map and its owner-set setter were removed.
    //
    // REMEDIATION (Phase O Stream 7). Holding / staking MBRN no longer
    // entitles a user to a CDP fee discount. The prior linear MBRN-supply
    // curve and all of its supporting state (the per-user supply-fraction
    // ratio, the curve ceiling, and the Staking-organ pointer) are
    // removed. `getDiscountFor` is now a one-tier lookup: the active
    // timed window, or zero.

    /// @notice Global timed-discount window. When `block.timestamp` is in
    ///         `[startTime, endTime]`, every call returns `discount`.
    ///         `endTime == 0` means "no active period".
    struct TimedDiscountPeriod {
        uint64 startTime;
        uint64 endTime;
        uint256 discount; // DECIMAL_FRACTIONAL
    }

    TimedDiscountPeriod public timedPeriod;

    // -----------------------------------------------------------------
    // Errors
    // -----------------------------------------------------------------

    error TimedDiscountAboveOne(uint256 attempted);
    error ZeroDuration();
    error NoActivePeriod();
    error PeriodNotExpired(uint64 nowTs, uint64 endTime);
    error UnknownConfigField(bytes32 fieldId);

    // -----------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------

    event TimedPeriodSet(uint64 startTime, uint64 endTime, uint256 discount);
    event TimedPeriodCleared();

    // -----------------------------------------------------------------
    // Constructor
    // -----------------------------------------------------------------

    /// @param owner_       organ owner (timelock proposer)
    /// @param governance_  organ governance (immediate-action multisig)
    /// @dev    No cross-organ wiring remains after the MBRN-curve deletion
    ///         (Phase O Stream 7), so `_initialized` is flipped directly
    ///         in the constructor — the legacy `initialize(staking_)`
    ///         path has nothing to set. `renounceOwnership` (which is
    ///         `whenInitialized`) continues to work.
    constructor(address owner_, address governance_) {
        _initAccessControl(owner_, governance_);
        _initialized = true;
        emit Initialized(msg.sender);
    }

    // -----------------------------------------------------------------
    // Owner-only setters
    // -----------------------------------------------------------------

    /// @notice Open a timed-discount window. Owner-only.
    /// @param  startTime      window start (`0` defaults to `block.timestamp`)
    /// @param  durationHours  window length in HOURS (OQ#6: multiplied by
    ///                        3600 to get seconds; the Rust bug at
    ///                        `contracts.rs:330` used `* 60`)
    /// @param  discount       DECIMAL_FRACTIONAL; ≤ 1e18
    function setDiscountPeriod(uint64 startTime, uint64 durationHours, uint256 discount)
        external
        onlyOwner
        nonReentrant
    {
        if (durationHours == 0) revert ZeroDuration();
        if (discount > MembraneConstants.DECIMAL_FRACTIONAL) {
            revert TimedDiscountAboveOne(discount);
        }
        uint64 effectiveStart = startTime == 0 ? uint64(block.timestamp) : startTime;
        // OQ#6 — hours -> seconds via `* 3600` (the docstring's intent),
        // intentionally diverging from the Rust `* 60` bug.
        uint64 endTime = effectiveStart + durationHours * 3600;
        timedPeriod = TimedDiscountPeriod({startTime: effectiveStart, endTime: endTime, discount: discount});
        emit TimedPeriodSet(effectiveStart, endTime, discount);
    }

    /// @notice Clear the active timed-discount window once expired. Anyone
    ///         may call (gas-payer permissionless), but the period must be
    ///         past `endTime`. Mirrors Rust `clear_timed_discount_period`.
    function clearDiscountPeriod() external nonReentrant {
        TimedDiscountPeriod memory p = timedPeriod;
        if (p.endTime == 0) revert NoActivePeriod();
        uint64 nowTs = uint64(block.timestamp);
        if (nowTs <= p.endTime) revert PeriodNotExpired(nowTs, p.endTime);
        delete timedPeriod;
        emit TimedPeriodCleared();
    }

    // -----------------------------------------------------------------
    // Timelocked config — `_applyConfigChange`
    // -----------------------------------------------------------------

    /// @inheritdoc MembraneAccessControl
    /// @dev    No timelocked fields remain after the MBRN-curve deletion
    ///         (Phase O Stream 7). Any `fieldId` reverts
    ///         `UnknownConfigField`. The override is retained so the base
    ///         contract's timelock surface stays well-typed; if future
    ///         fields are added they slot in here.
    function _applyConfigChange(bytes32 fieldId, bytes memory /*newValue*/) internal pure override {
        revert UnknownConfigField(fieldId);
    }

    // -----------------------------------------------------------------
    // Public view — consumed by CDP.borrowRate
    // -----------------------------------------------------------------

    /// @notice One-tier discount lookup for `user`.
    /// @return discountBps DECIMAL_FRACTIONAL (1e18 == 100%). The CDP scales
    ///         this against its own per-position rate.
    /// @dev    Returns the active timed-window discount if `block.timestamp`
    ///         lies in `[startTime, endTime]`, otherwise zero. There is no
    ///         per-user discount path: the prior static-override tier and
    ///         the MBRN-supply curve are both removed.
    function getDiscountFor(address /*user*/) external view returns (uint256 discountBps) {
        TimedDiscountPeriod memory p = timedPeriod;
        if (p.endTime != 0) {
            uint256 nowTs = block.timestamp;
            if (nowTs >= p.startTime && nowTs <= p.endTime) {
                return p.discount;
            }
        }
        return 0;
    }
}
