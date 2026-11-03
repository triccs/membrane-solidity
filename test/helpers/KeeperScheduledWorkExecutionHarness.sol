// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {KeeperScheduledWorkBinding as Binding} from "../../contracts/lib/KeeperScheduledWorkBinding.sol";
import {IScheduledOneShot4626} from "../../contracts/interfaces/IScheduledOneShot4626.sol";
import {IAsyncExitLedger} from "../../contracts/interfaces/IAsyncExitLedger.sol";
import {ScheduledOneShot4626Factory} from "../../contracts/vaults/ScheduledOneShot4626Factory.sol";
import {KeeperWorkRootLedger} from "../../contracts/vaults/KeeperWorkRootLedger.sol";

/// @notice TEST ONLY. Authorizer stands in for missing production demand/basis provenance.
/// @dev No production forwarding, economics, payment or custody integration is established here.
contract KeeperScheduledWorkExecutionHarness {
    using Binding for Binding.State;
    using SafeERC20 for IERC20;

    address public immutable authorizer;
    address public immutable factory;
    address public immutable venue;
    address public immutable asset;
    address public immutable child;
    KeeperWorkRootLedger public immutable work;
    Binding.State private _state;
    bool public rejectAfterStart;
    bool public rejectAfterFinalize;

    error OnlyTestAuthorizer();
    error InstrumentedPostCheck();

    struct LocalFrame {
        bool configured;
        bool entered;
        bool hasActiveDemand;
        bytes32 activeDemandId;
        bytes32 bindingHash;
        Binding.Pins pins;
        Binding.Flight flight;
    }

    constructor(address factory_, address venue_, address asset_) {
        authorizer = msg.sender;
        factory = factory_;
        venue = venue_;
        asset = asset_;
        work = new KeeperWorkRootLedger(address(this));
        child = ScheduledOneShot4626Factory(factory_).predictTerminal(address(this), venue_, asset_);
    }

    modifier onlyAuthorizer() {
        if (msg.sender != authorizer) revert OnlyTestAuthorizer();
        _;
    }

    function activate() external {
        _state.configure(Binding.Pins(factory, child, address(work), venue, asset));
    }

    function admit(bytes32 demandId, uint256 shares, uint256 authenticatedBasis)
        external
        onlyAuthorizer
        returns (bytes32 root, bool added)
    {
        return _state.admit(demandId, shares, authenticatedBasis);
    }

    function fundAndDeposit(uint256 assets) external onlyAuthorizer returns (uint256 shares) {
        IERC20(asset).safeTransferFrom(msg.sender, address(this), assets);
        IERC20(asset).forceApprove(child, assets);
        shares = IScheduledOneShot4626(child).deposit(assets, address(this));
        IERC20(asset).forceApprove(child, 0);
    }

    /// @dev One atomic method, no keeper-selected snapshots, bindings, amounts or basis.
    function start(bytes32 demandId) external returns (Binding.Evidence memory e) {
        (uint256 shares, uint256 basis) = _state.beginStart(demandId);
        (uint256 ticketId, bytes32 key) = IScheduledOneShot4626(child).requestExit(shares, basis);
        e = _state.completeStart(demandId, ticketId, key);
        if (rejectAfterStart) revert InstrumentedPostCheck();
    }

    function finalize(bytes32 demandId) external returns (Binding.Evidence memory e) {
        if (_state.beginFinalize(demandId)) {
            (uint256 ticketId, uint256 receipt) = IScheduledOneShot4626(child).finalizeExit();
            e = _state.completeFinalize(demandId, ticketId, receipt);
        } else {
            e = _state.demands[demandId].terminalEvidence;
        }
        if (rejectAfterFinalize) revert InstrumentedPostCheck();
    }

    function reconcile(bytes32 demandId) external returns (Binding.Evidence memory) {
        return _state.reconcile(demandId);
    }

    function demand(bytes32 id) external view returns (Binding.Demand memory) {
        return _state.demands[id];
    }

    function bindingHash() external view returns (bytes32) {
        return _state.bindingHash;
    }

    function entered() external view returns (bool) {
        return _state.entered;
    }

    function hasActiveDemand() external view returns (bool) {
        return _state.hasActiveDemand;
    }

    /// @dev Read-only visibility into the transient frame; no split begin/complete entrypoints.
    function localFrame() external view returns (LocalFrame memory) {
        return LocalFrame(
            _state.configured, _state.entered, _state.hasActiveDemand, _state.activeDemandId,
            _state.bindingHash, _state.pins, _state.flight
        );
    }

    /// @dev Bounded read-only observer. Matches the test's independent slow ABI/hash shape.
    function observedBindingDigest(
        bytes32 target, bytes32[5] calldata unrelated, uint256[2] calldata ticketIds, bytes32[2] calldata oldKeys
    ) external view returns (bytes32) {
        IAsyncExitLedger ledger = IAsyncExitLedger(IScheduledOneShot4626(child).asyncExitLedger());
        Binding.Demand[5] memory unrelatedDemands;
        for (uint256 i; i < unrelatedDemands.length; ++i) {
            unrelatedDemands[i] = _state.demands[unrelated[i]];
        }
        // Demand and nested Evidence contain only static ABI fields. The fixed array
        // encodes identically to the previous five ordered full Demand operands.
        bytes32 unrelatedHash = keccak256(abi.encode(
            unrelatedDemands, ledger.ticket(ticketIds[0]),
            ledger.ticket(ticketIds[1]), ledger.externalKeyUsed(venue, oldKeys[0]),
            ledger.externalKeyUsed(venue, oldKeys[1])
        ));
        LocalFrame memory frame = LocalFrame(
            _state.configured, _state.entered, _state.hasActiveDemand, _state.activeDemandId,
            _state.bindingHash, _state.pins, _state.flight
        );
        return keccak256(abi.encode(frame, _state.demands[target], unrelatedHash));
    }

    /// @dev Instrumented outer-controller fault; not a reachable honest-family poststate mismatch.
    function setPostCheckFaults(bool startFault, bool finalizeFault) external onlyAuthorizer {
        rejectAfterStart = startFault;
        rejectAfterFinalize = finalizeFault;
    }

    /// @dev Negative fixture: a controller request outside the binding must not be adopted as START.
    function unboundRequest(uint256 shares, uint256 basis) external onlyAuthorizer returns (uint256, bytes32) {
        return IScheduledOneShot4626(child).requestExit(shares, basis);
    }
}

/// @dev Negative-test probe only: accepts no venue operations, assets or economic rights.
contract KeeperScheduledBindingProbe {
    using Binding for Binding.State;
    Binding.State private _state;

    function configure(Binding.Pins calldata pins) external {
        _state.configure(pins);
    }
}
