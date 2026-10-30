// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IScheduledOneShot4626} from "../interfaces/IScheduledOneShot4626.sol";
import {IAsyncExitLedger} from "../interfaces/IAsyncExitLedger.sol";
import {IKeeperWorkRootLedger} from "../interfaces/IKeeperWorkRootLedger.sol";
import {ScheduledOneShot4626Factory} from "../vaults/ScheduledOneShot4626Factory.sol";

/// @notice Internal demand-to-ticket evidence, without venue mutation or economic accounting.
/// @dev A trusted atomic controller must pair begin/complete around the real child call.
///      Admission assumes authenticated per-demand shares/basis; it does not establish that provenance.
///      No formal-verification or production-wiring closure is claimed by this library.
library KeeperScheduledWorkBinding {
    bytes32 internal constant ROOT_DOMAIN = keccak256("membrane.keeper-scheduled-work.root.v1");
    bytes32 private constant _FACT_DOMAIN = keccak256("membrane.keeper-scheduled-work.facts.v1");
    bytes32 private constant _BINDING_DOMAIN = keccak256("membrane.keeper-scheduled-work.binding.v1");

    enum Phase {
        NONE,
        COMMITTED,
        STARTED,
        SETTLED_EXECUTED,
        SETTLED_OBSERVED
    }
    enum Kind {
        START_EXECUTED,
        FINALIZE_EXECUTED,
        EXTERNAL_SETTLEMENT_OBSERVED
    }

    struct Pins {
        address factory;
        address child;
        address workRootLedger;
        address venue;
        address asset;
    }

    struct Evidence {
        Kind kind;
        bytes32 demandId;
        bytes32 rootId;
        bytes32 actionKey;
        bytes32 bindingHash;
        uint256 ticketId;
        bytes32 externalKey;
        uint256 requestEpoch;
        uint256 shares;
        uint256 principalBasis;
        uint256 terminalReceipt;
        uint256 realizedYield;
        uint256 realizedLoss;
        address executingCaller; // Observed call provenance only, never a payee decision.
        bytes32 beforeHash;
        bytes32 afterHash;
    }

    struct Demand {
        bool exists;
        bytes32 factsHash;
        bytes32 rootId;
        uint256 shares;
        uint256 principalBasis;
        Phase phase;
        uint256 requestEpoch;
        uint256 ticketId;
        bytes32 externalKey;
        Evidence startEvidence;
        Evidence terminalEvidence;
    }

    struct Flight {
        bytes32 demandId;
        uint8 operation;
        uint256 epoch;
        uint256 ticketCount;
        uint256 balance;
        uint256 supply;
        uint256 receipts;
        bytes32 beforeHash;
    }

    struct State {
        bool configured;
        bool entered;
        bool hasActiveDemand;
        bytes32 activeDemandId;
        bytes32 bindingHash;
        Pins pins;
        Flight flight;
        mapping(bytes32 => Demand) demands;
    }

    error AlreadyConfigured();
    error NotConfigured();
    error InvalidBinding();
    error ReentrantWork();
    error InvalidDemand();
    error DemandConflict();
    error InvalidPhase();
    error ActiveDemand();
    error InvalidTransition();

    event DemandCommitted(bytes32 indexed demandId, bytes32 indexed rootId, bytes32 factsHash);
    event ExecutionRecorded(bytes32 indexed actionKey, bytes32 indexed rootId, Kind kind, uint256 ticketId);
    event SettlementObserved(bytes32 indexed rootId, uint256 indexed ticketId);

    function configure(State storage s, Pins memory pins) internal {
        if (s.entered) revert ReentrantWork();
        if (s.configured) revert AlreadyConfigured();
        bytes32 hash = _binding(pins);
        s.pins = pins;
        s.bindingHash = hash;
        s.configured = true;
    }

    function rootId(bytes32 demandId) internal view returns (bytes32) {
        return keccak256(abi.encode(ROOT_DOMAIN, block.chainid, address(this), demandId));
    }

    /// @dev The caller-controller must authenticate and consume this demand upstream.
    function admit(State storage s, bytes32 demandId, uint256 shares, uint256 basis)
        internal
        returns (bytes32 root, bool added)
    {
        _enter(s);
        if (shares == 0) revert InvalidDemand();
        root = rootId(demandId);
        bytes32 facts = keccak256(abi.encode(_FACT_DOMAIN, s.bindingHash, root, demandId, shares, basis));
        Demand storage d = s.demands[demandId];
        if (d.exists) {
            if (d.factsHash != facts) revert DemandConflict();
            _leave(s);
            return (root, false);
        }
        d.exists = true;
        d.factsHash = facts;
        d.rootId = root;
        d.shares = shares;
        d.principalBasis = basis;
        d.phase = Phase.COMMITTED;
        emit DemandCommitted(demandId, root, facts);
        _leave(s);
        return (root, true);
    }

    /// @dev Captures prestate in controller storage. Only completeStart may release this guard.
    function beginStart(State storage s, bytes32 demandId) internal returns (uint256 shares, uint256 basis) {
        _enter(s);
        Demand storage d = _demand(s, demandId);
        if (d.phase != Phase.COMMITTED) revert InvalidPhase();
        if (s.hasActiveDemand) revert ActiveDemand();
        IScheduledOneShot4626 child = IScheduledOneShot4626(s.pins.child);
        if (child.activeTicketId() != 0 || child.activeExternalKey() != bytes32(0)) revert InvalidTransition();
        Flight storage f = s.flight;
        f.demandId = demandId;
        f.operation = 1;
        f.epoch = child.requestEpoch();
        f.ticketCount = IAsyncExitLedger(child.asyncExitLedger()).ticketCount();
        f.balance = child.balanceOf(address(this));
        f.supply = child.totalSupply();
        f.beforeHash = keccak256(abi.encode(f.epoch, f.ticketCount, f.balance, f.supply));
        return (d.shares, d.principalBasis);
    }

    function completeStart(State storage s, bytes32 demandId, uint256 returnedTicket, bytes32 returnedKey)
        internal
        returns (Evidence memory e)
    {
        _flight(s, demandId, 1);
        Demand storage d = s.demands[demandId];
        IScheduledOneShot4626 child = IScheduledOneShot4626(s.pins.child);
        IAsyncExitLedger ledger = IAsyncExitLedger(child.asyncExitLedger());
        uint256 ticketId = child.activeTicketId();
        bytes32 key = child.activeExternalKey();
        if (
            ticketId != s.flight.ticketCount + 1 || ledger.ticketCount() != ticketId || ticketId != returnedTicket
                || key == bytes32(0) || key != returnedKey || child.requestEpoch() != s.flight.epoch + 1
                || s.flight.balance < d.shares || child.balanceOf(address(this)) != s.flight.balance - d.shares
                || s.flight.supply < d.shares || child.totalSupply() != s.flight.supply - d.shares
        ) revert InvalidTransition();
        IAsyncExitLedger.Ticket memory t = ledger.ticket(ticketId);
        _ticket(s, d, t, key);
        if (t.state != IAsyncExitLedger.State.PENDING || t.cumulativeTerminalReceipts != 0) revert InvalidTransition();
        d.ticketId = ticketId;
        d.externalKey = key;
        d.requestEpoch = child.requestEpoch();
        d.phase = Phase.STARTED;
        s.hasActiveDemand = true;
        s.activeDemandId = demandId;
        e = _evidence(s, d, demandId, t, Kind.START_EXECUTED);
        d.startEvidence = e;
        emit ExecutionRecorded(e.actionKey, d.rootId, e.kind, ticketId);
        _leave(s);
    }

    /// @return executeChild False means the same ticket was already externally settled and observed.
    function beginFinalize(State storage s, bytes32 demandId) internal returns (bool executeChild) {
        _enter(s);
        Demand storage d = _active(s, demandId);
        IScheduledOneShot4626 child = IScheduledOneShot4626(s.pins.child);
        IAsyncExitLedger.Ticket memory t = IAsyncExitLedger(child.asyncExitLedger()).ticket(d.ticketId);
        _ticket(s, d, t, d.externalKey);
        if (t.state == IAsyncExitLedger.State.SETTLED) {
            _observe(s, d, demandId, t);
            _leave(s);
            return false;
        }
        if (
            t.state != IAsyncExitLedger.State.PENDING || t.cumulativeTerminalReceipts != 0
                || child.activeTicketId() != d.ticketId || child.activeExternalKey() != d.externalKey
                || child.requestEpoch() != d.requestEpoch
        ) revert InvalidTransition();
        s.flight.demandId = demandId;
        s.flight.operation = 2;
        s.flight.epoch = child.requestEpoch();
        s.flight.ticketCount = IAsyncExitLedger(child.asyncExitLedger()).ticketCount();
        s.flight.receipts = t.cumulativeTerminalReceipts;
        s.flight.beforeHash = keccak256(abi.encode(t, s.flight.epoch, s.flight.ticketCount));
        return true;
    }

    function completeFinalize(State storage s, bytes32 demandId, uint256 returnedTicket, uint256 returnedReceipt)
        internal
        returns (Evidence memory e)
    {
        _flight(s, demandId, 2);
        Demand storage d = _active(s, demandId);
        IScheduledOneShot4626 child = IScheduledOneShot4626(s.pins.child);
        IAsyncExitLedger ledger = IAsyncExitLedger(child.asyncExitLedger());
        IAsyncExitLedger.Ticket memory t = ledger.ticket(d.ticketId);
        _ticket(s, d, t, d.externalKey);
        if (
            returnedTicket != d.ticketId || t.state != IAsyncExitLedger.State.SETTLED
                || t.cumulativeTerminalReceipts < s.flight.receipts
                || returnedReceipt != t.cumulativeTerminalReceipts - s.flight.receipts
                || ledger.ticketCount() != s.flight.ticketCount
        ) revert InvalidTransition();
        _terminalChild(child, d);
        e = _evidence(s, d, demandId, t, Kind.FINALIZE_EXECUTED);
        d.phase = Phase.SETTLED_EXECUTED;
        d.terminalEvidence = e;
        s.hasActiveDemand = false;
        emit ExecutionRecorded(e.actionKey, d.rootId, e.kind, d.ticketId);
        _leave(s);
    }

    function reconcile(State storage s, bytes32 demandId) internal returns (Evidence memory e) {
        _enter(s);
        Demand storage d = _demand(s, demandId);
        if (d.phase == Phase.SETTLED_EXECUTED || d.phase == Phase.SETTLED_OBSERVED) {
            e = d.terminalEvidence;
        } else {
            d = _active(s, demandId);
            IAsyncExitLedger.Ticket memory t =
                IAsyncExitLedger(IScheduledOneShot4626(s.pins.child).asyncExitLedger()).ticket(d.ticketId);
            _ticket(s, d, t, d.externalKey);
            if (t.state != IAsyncExitLedger.State.SETTLED) revert InvalidTransition();
            e = _observe(s, d, demandId, t);
        }
        _leave(s);
    }

    function _observe(State storage s, Demand storage d, bytes32 demandId, IAsyncExitLedger.Ticket memory t)
        private
        returns (Evidence memory e)
    {
        _terminalChild(IScheduledOneShot4626(s.pins.child), d);
        s.flight.beforeHash = keccak256(abi.encode(t, d.requestEpoch));
        e = _evidence(s, d, demandId, t, Kind.EXTERNAL_SETTLEMENT_OBSERVED);
        d.phase = Phase.SETTLED_OBSERVED;
        d.terminalEvidence = e;
        s.hasActiveDemand = false;
        emit SettlementObserved(d.rootId, d.ticketId);
    }

    function _terminalChild(IScheduledOneShot4626 child, Demand storage d) private view {
        if (
            child.activeTicketId() != 0 || child.activeExternalKey() != bytes32(0)
                || child.requestEpoch() != d.requestEpoch
        ) revert InvalidTransition();
    }

    function _evidence(State storage s, Demand storage d, bytes32 demandId, IAsyncExitLedger.Ticket memory t, Kind kind)
        private
        view
        returns (Evidence memory e)
    {
        e.kind = kind;
        e.demandId = demandId;
        e.rootId = d.rootId;
        e.bindingHash = s.bindingHash;
        e.actionKey = IKeeperWorkRootLedger(s.pins.workRootLedger)
            .actionKey(
                d.rootId,
                kind == Kind.START_EXECUTED ? IKeeperWorkRootLedger.Stage.START : IKeeperWorkRootLedger.Stage.FINALIZE,
                0
            );
        e.ticketId = d.ticketId;
        e.externalKey = d.externalKey;
        e.requestEpoch = d.requestEpoch;
        e.shares = d.shares;
        e.principalBasis = d.principalBasis;
        e.terminalReceipt = t.cumulativeTerminalReceipts;
        e.realizedYield = t.realizedYield;
        e.realizedLoss = t.realizedLoss;
        e.executingCaller = kind == Kind.EXTERNAL_SETTLEMENT_OBSERVED ? address(0) : msg.sender;
        e.beforeHash = s.flight.beforeHash;
        e.afterHash = keccak256(abi.encode(t, IScheduledOneShot4626(s.pins.child).activeTicketId(), d.requestEpoch));
    }

    function _ticket(State storage s, Demand storage d, IAsyncExitLedger.Ticket memory t, bytes32 key) private view {
        if (
            t.venue != s.pins.venue || t.terminalAsset != s.pins.asset || t.beneficiary != address(this)
                || t.externalKey != key || t.retiredReceiptUnits != d.shares
                || t.reservedPrincipalBasis != d.principalBasis || t.capabilities != 0x03
                || t.intermediateAsset != address(0) || t.bridgeAsset != address(0) || t.attempts != 1 || t.staleAt != 0
                || t.immediateTerminalReceipt != 0 || t.bridgeAdvance != 0 || t.cumulativeIntermediateReceipts != 0
                || t.cumulativeIntermediateConsumed != 0 || t.returnedReceiptUnits != 0 || t.restoredPrincipalBasis != 0
        ) revert InvalidTransition();
    }

    function _demand(State storage s, bytes32 id) private view returns (Demand storage d) {
        d = s.demands[id];
        if (!d.exists) revert InvalidDemand();
    }

    function _active(State storage s, bytes32 id) private view returns (Demand storage d) {
        d = _demand(s, id);
        if (d.phase != Phase.STARTED || !s.hasActiveDemand || s.activeDemandId != id) revert InvalidPhase();
    }

    function _enter(State storage s) private {
        if (!s.configured) revert NotConfigured();
        if (s.entered) revert ReentrantWork();
        s.entered = true;
        _checkPins(s);
    }

    function _flight(State storage s, bytes32 id, uint8 operation) private view {
        if (!s.entered || s.flight.demandId != id || s.flight.operation != operation) revert InvalidTransition();
        _checkPins(s);
    }

    function _leave(State storage s) private {
        delete s.flight;
        s.entered = false;
    }

    function _checkPins(State storage s) private view {
        if (_binding(s.pins) != s.bindingHash) revert InvalidBinding();
    }

    function _binding(Pins memory p) private view returns (bytes32) {
        if (p.factory.code.length == 0 || p.child.code.length == 0 || p.workRootLedger.code.length == 0) {
            revert InvalidBinding();
        }
        ScheduledOneShot4626Factory factory = ScheduledOneShot4626Factory(p.factory);
        IScheduledOneShot4626.Binding memory b = IScheduledOneShot4626(p.child).binding();
        if (
            !factory.isFactoryTerminal(p.child) || b.factory != p.factory || b.controller != address(this)
                || b.venue != p.venue || b.terminalAsset != p.asset || b.intermediateAsset != address(0)
                || b.bridgeAsset != address(0) || b.familyId != factory.familyId()
                || b.familyVersion != factory.familyVersion() || b.capabilities != factory.capabilities()
                || b.finalityProfileHash != factory.finalityProfileHash()
                || b.configurationHash != factory.configurationHash(address(this), p.venue, p.asset)
                || factory.terminalFor(b.configurationHash) != p.child
                || IAsyncExitLedger(b.asyncExitLedger).vault() != p.child
                || IKeeperWorkRootLedger(p.workRootLedger).vault() != address(this)
        ) revert InvalidBinding();
        return keccak256(
            abi.encode(_BINDING_DOMAIN, block.chainid, address(this), p, b, factory.terminalRuntimeCodehash(p.child))
        );
    }
}
