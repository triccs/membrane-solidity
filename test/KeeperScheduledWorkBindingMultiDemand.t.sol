// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {KeeperScheduledWorkBindingPropertyBase} from "./KeeperScheduledWorkBindingProperties.t.sol";
import {KeeperScheduledWorkBinding as Binding} from "../contracts/lib/KeeperScheduledWorkBinding.sol";
import {IAsyncExitLedger} from "../contracts/interfaces/IAsyncExitLedger.sol";
import {IKeeperWorkRootLedger} from "../contracts/interfaces/IKeeperWorkRootLedger.sol";
import {KeeperScheduledWorkExecutionHarness as Harness} from "./helpers/KeeperScheduledWorkExecutionHarness.sol";

/// @notice Four-demand sequences against the real factory/child/ledgers and atomic test controller.
/// @dev Reuses the existing exact-payout external venue fixture; adds no doubles or production authority.
///      Demand/basis provenance and factory selection remain trusted test inputs. No payment policy,
///      venue conformance, cryptographic injectivity or complete state-space proof is established.
///      Bounded fuzz: four requests, six reachable queued-ID orders, both observation entrypoints.
///      Tests and native compilation NOT RUN at authoring.
contract KeeperScheduledWorkBindingMultiDemandTest is KeeperScheduledWorkBindingPropertyBase {
    uint256 private constant FUNDED = 1e24;

    struct DemandCase {
        bytes32 id;
        Binding.Demand expected;
        IAsyncExitLedger.Ticket expectedTicket;
    }

    function test_Order123_FirstObservedViaReconcile() public {
        _sequence(17, 23, 0, false);
    }

    function test_Order123_FirstObservedViaFinalize() public {
        _sequence(17, 23, 0, true);
    }

    function test_Order231_FirstObservedViaReconcile() public {
        _sequence(17, 23, 1, false);
    }

    function test_Order231_FirstObservedViaFinalize() public {
        _sequence(17, 23, 1, true);
    }

    function test_Order312_FirstObservedViaReconcile() public {
        _sequence(17, 23, 2, false);
    }

    function test_Order312_FirstObservedViaFinalize() public {
        _sequence(17, 23, 2, true);
    }

    function test_Order132_FirstObservedViaReconcile() public {
        _sequence(17, 23, 3, false);
    }

    function test_Order132_FirstObservedViaFinalize() public {
        _sequence(17, 23, 3, true);
    }

    function test_Order213_FirstObservedViaReconcile() public {
        _sequence(17, 23, 4, false);
    }

    function test_Order213_FirstObservedViaFinalize() public {
        _sequence(17, 23, 4, true);
    }

    function test_Order321_FirstObservedViaReconcile() public {
        _sequence(17, 23, 5, false);
    }

    function test_Order321_FirstObservedViaFinalize() public {
        _sequence(17, 23, 5, true);
    }

    function testFuzz_QueuedDemandOrderPreservesEveryCommitment(
        uint64 sharesSeed,
        uint96 basisSeed,
        uint8 orderSeed,
        bool observeViaFinalize
    ) public {
        _sequence(sharesSeed, basisSeed, orderSeed, observeViaFinalize);
    }

    function _sequence(uint64 sharesSeed, uint96 basisSeed, uint8 orderSeed, bool observeViaFinalize) private {
        DemandCase[4] memory cases;
        for (uint256 i; i < 4; ++i) {
            // Distinct opaque IDs without assuming different hash inputs have different digests.
            cases[i].id = bytes32((uint256(sharesSeed) << 8) | i);
            cases[i].expected.shares = (uint256(sharesSeed) + 1) * (i + 1);
            cases[i].expected.principalBasis = uint256(basisSeed) + i;
        }
        // Total shares <= 10 * 2^64 < FUNDED: no balance/assumption-based fuzz discards.
        _assertFrame(cases, 0, false);
        _admit(cases[0]);
        _startCase(cases[0], 1, 0);
        for (uint256 i = 1; i < 4; ++i) {
            _admit(cases[i]);
        }
        _assertAll(cases, 1, true, 1);
        _rejectCrossIdAndConflicts(cases, 0);
        _assertAll(cases, 1, true, 1);
        _settleCase(cases, 0, 1, true, observeViaFinalize);

        uint256[3] memory order;
        order[0] = 1 + uint256(orderSeed) % 3;
        order[1] = 1 + order[0] % 3;
        order[2] = 1 + order[1] % 3;
        if ((orderSeed / 3) % 2 != 0) (order[1], order[2]) = (order[2], order[1]);
        uint256 retired = cases[0].expected.shares;
        for (uint256 step; step < 3; ++step) {
            uint256 slot = order[step];
            uint256 ordinal = step + 2;
            _startCase(cases[slot], ordinal, retired);
            retired += cases[slot].expected.shares;
            _assertAll(cases, ordinal, true, ordinal);
            // Replaying any earlier terminal ID must not clear or overwrite this newer active demand.
            _rejectCrossIdAndConflicts(cases, slot);
            _assertAll(cases, ordinal, true, ordinal);
            _settleCase(cases, slot, ordinal, step == 1, !observeViaFinalize);
        }
        _assertAll(cases, 4, false, 0);
        for (uint256 i; i < 4; ++i) {
            _replayPreservingFrame(cases[i].id, cases[i].expected.terminalEvidence, address(uint160(0x5000 + i)));
        }
        _assertAll(cases, 4, false, 0);
    }

    function _admit(DemandCase memory c) private {
        Binding.Demand memory d = c.expected;
        d.exists = true;
        d.rootId = _expectedRoot(c.id);
        d.factsHash =
            keccak256(abi.encode(FACT_DOMAIN, _expectedBindingHash(), d.rootId, c.id, d.shares, d.principalBasis));
        d.phase = Binding.Phase.COMMITTED;
        (bytes32 root, bool added) = controller.admit(c.id, d.shares, d.principalBasis);
        assertTrue(added);
        assertEq(root, d.rootId);
        _sameDemand(d, controller.demand(c.id));
    }

    function _startCase(DemandCase memory c, uint256 ordinal, uint256 previouslyRetired) private {
        Binding.Demand memory d = c.expected;
        d.phase = Binding.Phase.STARTED;
        d.ticketId = ordinal;
        d.requestEpoch = ordinal;
        d.externalKey = _key(ordinal);
        IAsyncExitLedger.Ticket memory t = c.expectedTicket;
        t.capabilities = 0x03;
        t.state = IAsyncExitLedger.State.PENDING;
        t.venue = address(venue);
        t.terminalAsset = address(asset);
        t.beneficiary = address(controller);
        t.externalKey = d.externalKey;
        t.retiredReceiptUnits = d.shares;
        t.reservedPrincipalBasis = d.principalBasis;
        t.openedAt = uint64(block.timestamp);
        t.lastProgressAt = uint64(block.timestamp);
        t.attempts = 1;
        Binding.Evidence memory expected = _identity(c, IKeeperWorkRootLedger.Stage.START);
        expected.kind = Binding.Kind.START_EXECUTED;
        expected.executingCaller = address(uint160(0x1000 + ordinal));
        expected.beforeHash =
            keccak256(abi.encode(ordinal - 1, ordinal - 1, FUNDED - previouslyRetired, FUNDED - previouslyRetired));
        expected.afterHash = keccak256(abi.encode(t, ordinal, ordinal));
        vm.prank(expected.executingCaller);
        _sameEvidence(expected, controller.start(c.id));
        d.startEvidence = expected;
        _sameDemand(d, controller.demand(c.id));
    }

    function _settleCase(DemandCase[4] memory cases, uint256 slot, uint256 ordinal, bool direct, bool viaFinalize)
        private
    {
        DemandCase memory c = cases[slot];
        Binding.Demand memory d = c.expected;
        bytes32 executedBefore = keccak256(abi.encode(c.expectedTicket, ordinal, ordinal));
        vm.warp(venue.unlock(address(child)));
        Binding.Evidence memory actual;
        address executor = address(uint160(0x2000 + ordinal));
        if (direct) {
            vm.prank(address(uint160(0x3000 + ordinal)));
            child.finalizeExit();
            _terminalTicket(c);
            // Real child is idle, but the binding must retain its old active ID until observation.
            _assertAll(cases, ordinal, true, 0);
            _rejectCrossIdAndConflicts(cases, slot);
            _assertAll(cases, ordinal, true, 0);
            vm.prank(executor);
            actual = viaFinalize ? controller.finalize(c.id) : controller.reconcile(c.id);
        } else {
            vm.prank(executor);
            actual = controller.finalize(c.id);
            _terminalTicket(c);
        }
        Binding.Evidence memory expected = _identity(c, IKeeperWorkRootLedger.Stage.FINALIZE);
        expected.kind = direct ? Binding.Kind.EXTERNAL_SETTLEMENT_OBSERVED : Binding.Kind.FINALIZE_EXECUTED;
        expected.executingCaller = direct ? address(0) : executor;
        expected.terminalReceipt = d.shares;
        expected.realizedYield = d.shares > d.principalBasis ? d.shares - d.principalBasis : 0;
        expected.realizedLoss = d.principalBasis > d.shares ? d.principalBasis - d.shares : 0;
        expected.beforeHash = direct ? keccak256(abi.encode(c.expectedTicket, ordinal)) : executedBefore;
        expected.afterHash = keccak256(abi.encode(c.expectedTicket, uint256(0), ordinal));
        _sameEvidence(expected, actual);
        d.phase = direct ? Binding.Phase.SETTLED_OBSERVED : Binding.Phase.SETTLED_EXECUTED;
        d.terminalEvidence = expected;
        _assertAll(cases, ordinal, false, 0);
    }

    function _terminalTicket(DemandCase memory c) private view {
        IAsyncExitLedger.Ticket memory t = c.expectedTicket;
        t.state = IAsyncExitLedger.State.SETTLED;
        t.cumulativeTerminalReceipts = c.expected.shares;
        t.realizedYield = t.cumulativeTerminalReceipts > t.reservedPrincipalBasis
            ? t.cumulativeTerminalReceipts - t.reservedPrincipalBasis
            : 0;
        t.realizedLoss = t.reservedPrincipalBasis > t.cumulativeTerminalReceipts
            ? t.reservedPrincipalBasis - t.cumulativeTerminalReceipts
            : 0;
        t.lastProgressAt = uint64(block.timestamp);
    }

    function _identity(DemandCase memory c, IKeeperWorkRootLedger.Stage stage)
        private
        view
        returns (Binding.Evidence memory e)
    {
        Binding.Demand memory d = c.expected;
        e.demandId = c.id;
        e.rootId = _expectedRoot(c.id);
        e.bindingHash = _expectedBindingHash();
        // Independent identity formula, cross-checked with the authentic work ledger below.
        e.actionKey = keccak256(abi.encode(address(controller), d.rootId, stage, uint256(0)));
        assertEq(e.actionKey, controller.work().actionKey(d.rootId, stage, 0));
        e.ticketId = d.ticketId;
        e.externalKey = _key(d.requestEpoch);
        e.requestEpoch = d.requestEpoch;
        e.shares = d.shares;
        e.principalBasis = d.principalBasis;
    }

    function _rejectCrossIdAndConflicts(DemandCase[4] memory cases, uint256 activeSlot) private {
        for (uint256 i; i < 4; ++i) {
            DemandCase memory c = cases[i];
            Binding.Demand memory d = c.expected;
            (bytes32 root, bool added) = controller.admit(c.id, d.shares, d.principalBasis);
            assertFalse(added);
            assertEq(root, d.rootId);
            bytes32 changedFacts = keccak256(
                abi.encode(FACT_DOMAIN, _expectedBindingHash(), d.rootId, c.id, d.shares + 1, d.principalBasis)
            );
            assertTrue(changedFacts != d.factsHash); // Pair-specific separation, no general hash axiom.
            vm.expectRevert(Binding.DemandConflict.selector);
            controller.admit(c.id, d.shares + 1, d.principalBasis);
            vm.expectRevert(
                i == activeSlot || d.phase != Binding.Phase.COMMITTED
                    ? Binding.InvalidPhase.selector
                    : Binding.ActiveDemand.selector
            );
            controller.start(c.id);
            if (i == activeSlot) continue;
            vm.expectRevert(Binding.InvalidPhase.selector);
            controller.finalize(c.id);
            if (d.phase == Binding.Phase.COMMITTED) {
                vm.expectRevert(Binding.InvalidPhase.selector);
                controller.reconcile(c.id);
            } else {
                _replayPreservingFrame(c.id, d.terminalEvidence, address(uint160(0x4000 + i)));
            }
        }
        bytes32 unknown = bytes32(type(uint256).max);
        _mustRevert(abi.encodeCall(controller.start, (unknown)), Binding.InvalidDemand.selector);
        _mustRevert(abi.encodeCall(controller.finalize, (unknown)), Binding.InvalidDemand.selector);
        _mustRevert(abi.encodeCall(controller.reconcile, (unknown)), Binding.InvalidDemand.selector);
    }

    function _assertAll(DemandCase[4] memory cases, uint256 started, bool bindingActive, uint256 childActive)
        private
        view
    {
        _assertFrame(cases, started, bindingActive);
        assertEq(controller.bindingHash(), _expectedBindingHash());
        assertEq(ledger.ticketCount(), started);
        assertEq(child.requestEpoch(), started);
        assertEq(controller.hasActiveDemand(), bindingActive);
        assertFalse(controller.entered());
        assertEq(child.activeTicketId(), childActive);
        assertEq(child.activeExternalKey(), childActive == 0 ? bytes32(0) : _key(childActive));
        uint256 retired;
        uint256 received;
        uint256 pending;
        for (uint256 i; i < 4; ++i) {
            DemandCase memory c = cases[i];
            Binding.Demand memory d = c.expected;
            _sameDemand(d, controller.demand(c.id));
            assertEq(d.rootId, _expectedRoot(c.id));
            assertEq(
                d.factsHash,
                keccak256(abi.encode(FACT_DOMAIN, _expectedBindingHash(), d.rootId, c.id, d.shares, d.principalBasis))
            );
            _noWork(d.rootId, started);
            if (d.ticketId == 0) continue;
            IAsyncExitLedger.Ticket memory t = ledger.ticket(d.ticketId);
            assertEq(keccak256(abi.encode(t)), keccak256(abi.encode(c.expectedTicket)));
            assertTrue(ledger.externalKeyUsed(address(venue), _key(d.requestEpoch)));
            retired += d.shares;
            received += c.expectedTicket.cumulativeTerminalReceipts;
            if (d.ticketId == childActive) pending = d.shares;
            if (t.state == IAsyncExitLedger.State.SETTLED) {
                assertEq(t.reservedPrincipalBasis + t.realizedYield, t.cumulativeTerminalReceipts + t.realizedLoss);
                assertEq(ledger.conservation(d.ticketId).pendingBasis, 0);
            }
            assertEq(asset.balanceOf(address(uint160(0x1000 + d.ticketId))), 0);
            assertEq(asset.balanceOf(address(uint160(0x2000 + d.ticketId))), 0);
        }
        assertEq(child.balanceOf(address(controller)), FUNDED - retired);
        assertEq(child.totalSupply(), FUNDED - retired);
        assertEq(venue.balanceOf(address(child)), FUNDED - retired);
        assertEq(venue.pending(address(child)), pending);
        assertEq(asset.balanceOf(address(controller)), received);
        assertEq(asset.balanceOf(address(venue)), FUNDED - received);
        assertEq(asset.balanceOf(address(child)), 0);
    }

    function _expectedFrame(DemandCase[4] memory cases, uint256 started, bool bindingActive)
        private
        view
        returns (Harness.LocalFrame memory)
    {
        bytes32 activeId;
        if (started != 0) {
            uint256 matches;
            for (uint256 i; i < cases.length; ++i) {
                if (cases[i].expected.ticketId == started) {
                    activeId = cases[i].id; // Zero is a valid opaque ID, not the missing-match sentinel.
                    matches++;
                }
            }
            assertEq(matches, 1, "exactly one expected latest-ticket identity");
        }
        Binding.Flight memory empty;
        return Harness.LocalFrame({
            configured: true,
            entered: false,
            hasActiveDemand: bindingActive,
            activeDemandId: activeId, // Retained after settlement until another START replaces it.
            bindingHash: _expectedBindingHash(),
            pins: Binding.Pins(child.factory(), address(child), address(controller.work()), address(venue), address(asset)),
            flight: empty
        });
    }

    function _assertFrame(DemandCase[4] memory cases, uint256 started, bool bindingActive) private view {
        assertEq(
            keccak256(abi.encode(controller.localFrame())),
            keccak256(abi.encode(_expectedFrame(cases, started, bindingActive)))
        );
    }

    function _replayPreservingFrame(bytes32 id, Binding.Evidence memory expected, address caller) private {
        bytes32 beforeFrame = keccak256(abi.encode(controller.localFrame()));
        vm.prank(caller);
        _sameEvidence(expected, controller.reconcile(id));
        assertEq(keccak256(abi.encode(controller.localFrame())), beforeFrame);
    }

    function _key(uint256 epoch) private view returns (bytes32) {
        return keccak256(
            abi.encode(
                keccak256("membrane.scheduled-one-shot.external-key.v1"),
                block.chainid,
                address(child),
                address(venue),
                epoch
            )
        );
    }
}
