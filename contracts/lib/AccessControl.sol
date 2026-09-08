// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MembraneConstants} from "./Constants.sol";

/// @title  MembraneAccessControl
/// @notice Two-role access control + 14d+2d timelocked config changes for the
///         Membrane port. Mirrors `specs/quint/lib/access_control.qnt`:
///         the `ConfigChangeRequest` shape, the
///         `gov_or_timelock_satisfied` predicate, and the
///         `inv_owner_governance_distinct` invariant.
/// @dev    Inheriting contracts:
///         - call `_initAccessControl(owner, governance)` from their
///           constructor / initializer,
///         - implement `_applyConfigChange(fieldId, newValue)` with per-field
///           decoding + hard-cap validation against `MembraneConstants`,
///         - guard Category-A actions with `require(_govOrTimelock(fieldId))`.
abstract contract MembraneAccessControl {
    // -----------------------------------------------------------------
    // State
    // -----------------------------------------------------------------

    address public owner;
    address public governance;

    /// @notice Pending owner from a 2-step transfer. Mirrors the Rust
    ///         `ownership_transfer: Option[Addr]` field across organs.
    address public pendingOwner;

    /// @notice One-shot cross-organ wiring flag (Phase O Stream 3.A).
    /// @dev    Concrete contracts gate their `initialize(...)` external on
    ///         `!_initialized`; the flag flips to true after wiring.
    ///         `renounceOwnership` requires this flag to be true so the
    ///         protocol cannot accidentally be left without a wired owner.
    bool internal _initialized;

    /// @notice Mirrors `quint/lib/access_control.qnt:32-39 ConfigChangeRequest`.
    /// @dev    `unlockTime  = createdAt + DEFAULT_TIMELOCK_REQUEST_S` (14 days).
    ///         `expireTime  = unlockTime + DEFAULT_TIMELOCK_EXECUTE_S` (2 days).
    ///         Outside the [unlockTime, expireTime] window, the request is
    ///         either too early (revert) or expired (revert).
    struct ConfigChangeRequest {
        bytes32 fieldId;
        bytes newValue;
        address proposer;
        uint64 createdAt;
        uint64 unlockTime;
        uint64 expireTime;
    }

    /// @notice Pending changes keyed by `fieldId`. Only one pending change
    ///         per field at a time — re-requesting the same field while a
    ///         prior request is still pending reverts.
    mapping(bytes32 => ConfigChangeRequest) public pendingChanges;

    // -----------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------

    event OwnerTransferProposed(address indexed current, address indexed proposed);
    event OwnerTransferAccepted(address indexed previous, address indexed current);
    event GovernanceUpdated(address indexed previous, address indexed current);
    event Initialized(address indexed by);
    event OwnershipRenounced(address indexed previous);

    event ConfigChangeRequested(
        bytes32 indexed fieldId, bytes newValue, address indexed proposer, uint64 unlockTime, uint64 expireTime
    );
    event ConfigChangeCancelled(bytes32 indexed fieldId);
    event ConfigChangeExecuted(bytes32 indexed fieldId, bytes newValue);

    // -----------------------------------------------------------------
    // Errors
    // -----------------------------------------------------------------

    error NotOwner();
    error NotGovernance();
    error NotOwnerOrGovernance();
    error NotPendingOwner();
    error OwnerGovernanceCollision();
    error ZeroAddress();
    error ChangeAlreadyPending(bytes32 fieldId);
    error NoPendingChange(bytes32 fieldId);
    error TimelockNotElapsed(uint64 nowTime, uint64 unlockTime);
    error TimelockExpired(uint64 nowTime, uint64 expireTime);
    /// @notice Thrown when `initialize(...)` is called more than once.
    /// @dev    Phase O Stream 3.A — cross-organ wiring is one-shot; siblings
    ///         can only be mutated by full-contract redeployment + migration.
    error AlreadyInitialized();
    /// @notice Thrown when an action requires `_initialized == true` but
    ///         the contract has not yet been wired.
    error NotInitialized();

    // -----------------------------------------------------------------
    // Modifiers
    // -----------------------------------------------------------------

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyGovernance() {
        if (msg.sender != governance) revert NotGovernance();
        _;
    }

    modifier onlyOwnerOrGovernance() {
        if (msg.sender != owner && msg.sender != governance) revert NotOwnerOrGovernance();
        _;
    }

    /// @notice Reverts unless `_initialized == true`.
    /// @dev    Used by `renounceOwnership` so deployments cannot drop the
    ///         owner role before cross-organ wiring is complete.
    modifier whenInitialized() {
        if (!_initialized) revert NotInitialized();
        _;
    }

    // -----------------------------------------------------------------
    // Initialization
    // -----------------------------------------------------------------

    /// @notice Set initial owner + governance. Must be distinct and non-zero.
    /// @dev    Concrete contracts call this from their constructor before
    ///         any state-changing logic.
    function _initAccessControl(address owner_, address governance_) internal {
        if (owner_ == address(0) || governance_ == address(0)) revert ZeroAddress();
        if (owner_ == governance_) revert OwnerGovernanceCollision();
        owner = owner_;
        governance = governance_;
        emit OwnerTransferAccepted(address(0), owner_);
        emit GovernanceUpdated(address(0), governance_);
    }

    // -----------------------------------------------------------------
    // Owner transfer (2-step, mirrors Rust ownership_transfer)
    // -----------------------------------------------------------------

    /// @notice Propose a new owner. Current owner only. The proposed owner
    ///         must call `acceptOwnerTransfer()` to claim it.
    function proposeOwnerTransfer(address proposed) external onlyOwner {
        if (proposed == address(0)) revert ZeroAddress();
        if (proposed == governance) revert OwnerGovernanceCollision();
        pendingOwner = proposed;
        emit OwnerTransferProposed(owner, proposed);
    }

    /// @notice Accept a pending owner transfer. Pending-owner only.
    function acceptOwnerTransfer() external {
        if (msg.sender != pendingOwner) revert NotPendingOwner();
        if (msg.sender == governance) revert OwnerGovernanceCollision();
        address previous = owner;
        owner = pendingOwner;
        pendingOwner = address(0);
        emit OwnerTransferAccepted(previous, owner);
    }

    /// @notice Cancel a pending owner transfer. Current owner only.
    function cancelOwnerTransfer() external onlyOwner {
        pendingOwner = address(0);
        emit OwnerTransferProposed(owner, address(0));
    }

    /// @notice Permanently relinquish the owner role. Only callable AFTER
    ///         `initialize(...)` has flipped `_initialized = true`.
    /// @dev    Phase O Stream 3.A — after this call, every `onlyOwner`
    ///         path reverts `NotOwner`. Cross-organ wiring (`initialize`)
    ///         is one-shot, so the protocol graph is frozen post-renounce.
    ///
    ///         THE TIMELOCK DIES WITH THE OWNER. `requestConfigChange` and
    ///         `cancelConfigChange` are both `onlyOwner`, so once
    ///         `owner == address(0)` **no new timelocked config change can
    ///         ever be opened**. Every field reachable only through
    ///         `_applyConfigChange` is permanently frozen at whatever value
    ///         it held at renounce time. The sole residue is a request that
    ///         was already pending when renounce fired: `executeConfigChange`
    ///         is permissionless, so such a request can still land inside its
    ///         2-day window — and can no longer be cancelled.
    ///
    ///         This is INTENDED, not an oversight. Owner is a launch-only
    ///         role that is renounced, never transferred to governance; the
    ///         14d+2d timelock is a launch-window tuning instrument, not an
    ///         ongoing governance mechanism. Per the project rule that no
    ///         ongoing path may be owner-gated, parameters that must keep
    ///         moving after launch are capital-aware (LtvDisco, adaptive
    ///         rates, cap controllers) rather than set by any admin role.
    ///         Widening these two gates to `onlyOwnerOrGovernance` would
    ///         VIOLATE that rule by creating a permanent admin param path.
    ///
    ///         What survives renounce is only `onlyGovernance` — and that
    ///         surface is deliberately circuit-breaker shaped (oracle
    ///         fallback/CB reset, debt CB trip, route-health gate, pause),
    ///         not parameter-setting. See `specs/verbose/04-infrastructure.md`
    ///         §4.3.3 and `specs/verbose/00-protocol-architecture.md` INV-6.
    function renounceOwnership() external onlyOwner whenInitialized {
        address previous = owner;
        owner = address(0);
        pendingOwner = address(0);
        emit OwnershipRenounced(previous);
    }

    /// @notice Read-only view of the one-shot init flag (Phase O Stream 3.A).
    function isInitialized() external view returns (bool) {
        return _initialized;
    }

    // -----------------------------------------------------------------
    // Governance update (gov-only, immediate, must remain distinct)
    // -----------------------------------------------------------------

    /// @notice Update the governance address. Governance-only.
    function updateGovernance(address newGovernance) external onlyGovernance {
        if (newGovernance == address(0)) revert ZeroAddress();
        if (newGovernance == owner) revert OwnerGovernanceCollision();
        address previous = governance;
        governance = newGovernance;
        emit GovernanceUpdated(previous, newGovernance);
    }

    // -----------------------------------------------------------------
    // Timelocked config changes
    // -----------------------------------------------------------------

    /// @notice Open a timelocked config change for `fieldId`. Owner-only.
    /// @dev    Window is [createdAt+14d, createdAt+16d]. Re-requesting an
    ///         already-pending field reverts; cancel first.
    function requestConfigChange(bytes32 fieldId, bytes calldata newValue) external onlyOwner {
        if (pendingChanges[fieldId].createdAt != 0) revert ChangeAlreadyPending(fieldId);

        uint64 createdAt = uint64(block.timestamp);
        uint64 unlockTime = createdAt + uint64(MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S);
        uint64 expireTime = unlockTime + uint64(MembraneConstants.DEFAULT_TIMELOCK_EXECUTE_S);

        pendingChanges[fieldId] = ConfigChangeRequest({
            fieldId: fieldId,
            newValue: newValue,
            proposer: msg.sender,
            createdAt: createdAt,
            unlockTime: unlockTime,
            expireTime: expireTime
        });

        emit ConfigChangeRequested(fieldId, newValue, msg.sender, unlockTime, expireTime);
    }

    /// @notice Cancel a pending change. Owner-only.
    function cancelConfigChange(bytes32 fieldId) external onlyOwner {
        if (pendingChanges[fieldId].createdAt == 0) revert NoPendingChange(fieldId);
        delete pendingChanges[fieldId];
        emit ConfigChangeCancelled(fieldId);
    }

    /// @notice Execute a pending change once unlocked. Permissionless —
    ///         anyone can pay gas to push the change through inside the
    ///         2-day window. Mirrors Rust's permissionless-execute pattern.
    function executeConfigChange(bytes32 fieldId) external {
        ConfigChangeRequest memory r = pendingChanges[fieldId];
        if (r.createdAt == 0) revert NoPendingChange(fieldId);

        uint64 nowTs = uint64(block.timestamp);
        if (nowTs < r.unlockTime) revert TimelockNotElapsed(nowTs, r.unlockTime);
        if (nowTs > r.expireTime) revert TimelockExpired(nowTs, r.expireTime);

        delete pendingChanges[fieldId];
        _applyConfigChange(fieldId, r.newValue);
        emit ConfigChangeExecuted(fieldId, r.newValue);
    }

    /// @notice Per-field decoding + hard-cap validation. Concrete contracts
    ///         override and switch on `fieldId`, decoding `newValue` per
    ///         the field's expected type and validating against the
    ///         appropriate `MembraneConstants` cap.
    function _applyConfigChange(bytes32 fieldId, bytes memory newValue) internal virtual;

    // -----------------------------------------------------------------
    // Auth predicate — `gov_or_timelock_satisfied` from Quint
    // -----------------------------------------------------------------

    /// @notice True if the call should be allowed for this `fieldId` under
    ///         either (a) governance multisig direct or (b) a satisfied
    ///         timelock window.
    /// @dev    Mirrors `quint/lib/access_control.qnt:gov_or_timelock_satisfied`.
    ///         Intended for Category-A action callsites that bypass
    ///         `executeConfigChange` (i.e., one-shot Cat-A actions whose value
    ///         is encoded in the calldata, not as a stored config field).
    ///
    ///         CURRENTLY UNUSED. As of the Phase O frozen-core pivot there is
    ///         no callsite for this predicate anywhere in `contracts/` — the
    ///         Category-A setters it was written for were folded into the
    ///         one-shot `initialize(...)` and deleted. It is retained solely
    ///         for 1:1 correspondence with the Quint model.
    ///
    ///         Consequence: governance has NO generic immediate-bypass of the
    ///         timelock. Governance's real powers are exactly the hand-written
    ///         `onlyGovernance` functions on the organs (Oracle fallback/CB,
    ///         `Debt.tripCircuitBreaker`, `LtvDisco.setRouteHealthGate`,
    ///         `PointsSystem.pauseRedemptions`, `Cdp.setCreditPrice`) plus
    ///         `updateGovernance`. NatSpec elsewhere calling governance "the
    ///         immediate-action role per `MembraneAccessControl`" refers to
    ///         those specific functions, not to a general capability granted
    ///         here. Do not cite this predicate as evidence that governance
    ///         can move a timelocked field — it cannot.
    function _govOrTimelock(bytes32 fieldId) internal view returns (bool) {
        if (msg.sender == governance) return true;
        ConfigChangeRequest memory r = pendingChanges[fieldId];
        if (r.createdAt == 0) return false;
        uint256 nowTs = block.timestamp;
        return nowTs >= r.unlockTime && nowTs <= r.expireTime;
    }
}
