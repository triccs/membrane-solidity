// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {KeeperScheduledWorkBinding as Binding} from "../contracts/lib/KeeperScheduledWorkBinding.sol";
import {IAsyncExitLedger} from "../contracts/interfaces/IAsyncExitLedger.sol";
import {IKeeperWorkRootLedger} from "../contracts/interfaces/IKeeperWorkRootLedger.sol";
import {IScheduledOneShotVenue} from "../contracts/interfaces/IScheduledOneShotVenue.sol";
import {ScheduledOneShot4626} from "../contracts/vaults/ScheduledOneShot4626.sol";
import {ScheduledOneShot4626Factory} from "../contracts/vaults/ScheduledOneShot4626Factory.sol";
import {AsyncExitLedger} from "../contracts/vaults/AsyncExitLedger.sol";
import {KeeperScheduledWorkExecutionHarness as Harness} from "./helpers/KeeperScheduledWorkExecutionHarness.sol";
import {SOSToken} from "./ScheduledOneShot4626Family.t.sol";
import {BindingRequestCallbackVenue} from "./KeeperScheduledWorkBinding.t.sol";

/// @notice Concrete START-frame checks, not EVM-to-Lean refinement or production admission provenance.
contract KeeperScheduledWorkStartFrameTest is Test {
    bytes32 private constant D = keccak256("start-frame-target");
    bytes32 private constant EXECUTED = keccak256("old-executed");
    bytes32 private constant OBSERVED = keccak256("old-observed");
    bytes32 private constant QUEUED = keccak256("queued");
    bytes32 private constant ABSENT = keccak256("absent");
    address private constant KEEPER = address(0xBEEF);
    SOSToken private asset;
    BindingRequestCallbackVenue private venue;
    ScheduledOneShot4626Factory private factory;
    Harness private controller;
    ScheduledOneShot4626 private child;
    IAsyncExitLedger private ledger;
    bytes32 private expectedCallbackBinding;
    // Packed observation counters reduce storage cost inside the bounded native request callback.
    uint64 private observations;
    uint64 private blockedMutations;
    bool private attemptMutation;

    event StartFrameDiagnosticWitness(
        address caller, bytes32 observedDigest, bytes32 expectedDigest, uint256 gasEntry, uint256 gasAfterDigest
    );

    function setUp() public {
        vm.warp(1_000_000);
        asset = new SOSToken();
        venue = new BindingRequestCallbackVenue(asset);
        factory = new ScheduledOneShot4626Factory(keccak256("start-frame-family"), 1);
        controller = new Harness(address(factory), address(venue), address(asset));
        child = ScheduledOneShot4626(factory.createTerminal(address(controller), address(venue), address(asset)));
        controller.activate();
        ledger = IAsyncExitLedger(child.asyncExitLedger());
        asset.mint(address(this), 1000e18);
        asset.approve(address(controller), 1000e18);
        controller.fundAndDeposit(1000e18);

        // Reach both terminal phases through real requests and settlements, never fabricated storage.
        controller.admit(EXECUTED, 100e18, 90e18);
        controller.start(EXECUTED);
        vm.warp(venue.unlock(address(child)));
        controller.finalize(EXECUTED);
        controller.admit(OBSERVED, 80e18, 70e18);
        controller.start(OBSERVED);
        vm.warp(venue.unlock(address(child)));
        child.finalizeExit();
        controller.reconcile(OBSERVED);
        controller.admit(QUEUED, 7e18, 6e18);
        controller.admit(bytes32(0), 9e18, 0);
    }

    function testFuzz_StartFrameObservedAndConsumedWithExactSuccessFrame(uint96 rawShares, uint96 rawBasis) public {
        uint256 shares = bound(uint256(rawShares), 1, 800e18);
        uint256 basis = uint256(rawBasis);
        _prepare(shares, basis);
        _assertSuccessfulStart();
        assertEq(observations, 1, "reachable native callback must have completed");
        assertFalse(venue.blocked(), "callback assertions must not be swallowed by venue");
    }

    function test_MalformedNativeResponseRestoresCompleteStartFrame() public {
        _prepare(450e18, 400e18);
        venue.setRequestFaults(true, false);
        bytes32 beforeHash = _completeStateHash();
        vm.expectRevert(abi.encodeWithSelector(
            ScheduledOneShot4626.MalformedReturn.selector, IScheduledOneShotVenue.request.selector, uint256(1)
        ));
        controller.start(D);
        _assertRestored(beforeHash);
        venue.setRequestFaults(false, true);
        beforeHash = _completeStateHash();
        vm.expectRevert(abi.encodeWithSelector(
            ScheduledOneShot4626.NativeRequestMismatch.selector, uint256(450e18 + 1), uint256(450e18)
        ));
        controller.start(D);
        _assertRestored(beforeHash);
        venue.setRequestFaults(false, false);
        _assertSuccessfulStart();
    }

    function test_BlockedCallbackMutationRestoresNestedStartFrame() public {
        _prepare(450e18, 400e18);
        attemptMutation = true;
        _assertSuccessfulStart();
        assertEq(observations, 1);
        assertEq(blockedMutations, 1, "nested START must be observed and rejected");
        assertFalse(venue.blocked(), "callback must finish its rollback assertions");
    }

    function test_OuterPostCheckFailureRestoresCompleteStartFrame() public {
        _prepare(450e18, 400e18);
        controller.setPostCheckFaults(true, false);
        bytes32 beforeHash = _completeStateHash();
        vm.expectRevert(Harness.InstrumentedPostCheck.selector);
        controller.start(D);
        _assertRestored(beforeHash);
        controller.setPostCheckFaults(false, false);
        _assertSuccessfulStart();
    }

    /// @dev Diagnostic only; this does not replace the four original correctness checks.
    function test_StartFrameDiagnosticWitnessAtReportedCounterexample() public {
        _prepare(2099277836416294521, 1);
        venue.arm(address(this), abi.encodeCall(this.observeStartFrameDiagnostic, ()));
        vm.recordLogs();
        _assertSuccessfulStart();
        Vm.Log[] memory recorded = vm.getRecordedLogs();
        bytes32 signature = keccak256("StartFrameDiagnosticWitness(address,bytes32,bytes32,uint256,uint256)");
        uint256 witnesses;
        for (uint256 i; i < recorded.length; ++i) {
            if (recorded[i].topics.length == 0 || recorded[i].topics[0] != signature) continue;
            assertEq(recorded[i].emitter, address(this));
            assertEq(recorded[i].topics.length, 1);
            (address caller, bytes32 observed, bytes32 expected, uint256 gasEntry, uint256 gasAfterDigest) =
                abi.decode(recorded[i].data, (address, bytes32, bytes32, uint256, uint256));
            assertEq(caller, address(venue));
            assertEq(observed, expectedCallbackBinding);
            assertEq(expected, expectedCallbackBinding);
            assertGt(gasEntry, gasAfterDigest);
            assertGt(gasAfterDigest, 0);
            witnesses++;
        }
        assertEq(witnesses, 1, "exactly one completed diagnostic callback witness");
        assertFalse(venue.blocked());
    }

    function observeStartFrameDiagnostic() external {
        uint256 gasEntry = gasleft();
        bytes32 observed = _bindingStateHash();
        uint256 gasAfterDigest = gasleft();
        emit StartFrameDiagnosticWitness(msg.sender, observed, expectedCallbackBinding, gasEntry, gasAfterDigest);
    }

    /// @dev Called by the existing venue's burn hook inside the real request(uint256).
    function observeStartFrame() external {
        assertEq(msg.sender, address(venue));
        // Includes every fixture-known demand and both prior tickets at the callback boundary.
        bytes32 observedBinding = _fastBindingStateHash();
        assertEq(observedBinding, expectedCallbackBinding);
        observations++;
        if (attemptMutation) {
            (bool ok, bytes memory reason) = address(controller).call(abi.encodeCall(Harness.start, (QUEUED)));
            assertFalse(ok);
            assertEq(reason, abi.encodeWithSelector(Binding.ReentrantWork.selector));
            assertEq(_fastBindingStateHash(), observedBinding, "blocked nested call restores the entire known binding frame");
            blockedMutations++;
        }
    }

    function _prepare(uint256 shares, uint256 basis) private {
        controller.admit(D, shares, basis);
        Harness.LocalFrame memory expected = controller.localFrame();
        assertTrue(expected.configured);
        assertFalse(expected.entered);
        assertFalse(expected.hasActiveDemand);
        expected.entered = true;
        expected.flight = Binding.Flight({
            demandId: D,
            operation: 1,
            epoch: child.requestEpoch(),
            ticketCount: ledger.ticketCount(),
            balance: child.balanceOf(address(controller)),
            supply: child.totalSupply(),
            receipts: 0,
            beforeHash: keccak256(abi.encode(
                child.requestEpoch(), ledger.ticketCount(), child.balanceOf(address(controller)), child.totalSupply()
            ))
        });
        Binding.Demand memory committed = controller.demand(D);
        assertEq(uint256(committed.phase), uint256(Binding.Phase.COMMITTED));
        // Capture and warm the bounded unrelated-demand/ticket read set before the native call.
        expectedCallbackBinding = keccak256(abi.encode(expected, committed, _unrelatedHash()));
        assertEq(_fastBindingStateHash(), _bindingStateHash(), "pre-START aggregate observer matches slow reads");
        venue.arm(address(this), abi.encodeCall(this.observeStartFrame, ()));
    }

    function _assertSuccessfulStart() private {
        Harness.LocalFrame memory beforeFrame = controller.localFrame();
        Binding.Demand memory expected = controller.demand(D);
        bytes32 unrelatedBefore = _unrelatedHash();
        bytes32 immutableBefore = _immutableHash();
        bytes32 workBefore = _workHash();
        uint256 balanceBefore = child.balanceOf(address(controller));
        uint256 supplyBefore = child.totalSupply();
        uint256 venueSharesBefore = venue.balanceOf(address(child));
        uint256 callsBefore = venue.requestCalls();
        bytes32 assetsBefore = _assetHash();
        vm.prank(KEEPER);
        Binding.Evidence memory actual = controller.start(D);

        bytes32 key = _nextKey(3);
        IAsyncExitLedger.Ticket memory ticket;
        ticket.capabilities = 0x03;
        ticket.state = IAsyncExitLedger.State.PENDING;
        ticket.venue = address(venue);
        ticket.terminalAsset = address(asset);
        ticket.beneficiary = address(controller);
        ticket.externalKey = key;
        ticket.retiredReceiptUnits = expected.shares;
        ticket.reservedPrincipalBasis = expected.principalBasis;
        ticket.openedAt = uint64(block.timestamp);
        ticket.lastProgressAt = uint64(block.timestamp);
        ticket.attempts = 1;
        assertEq(keccak256(abi.encode(ledger.ticket(3))), keccak256(abi.encode(ticket)));
        assertEq(ledger.ticketCount(), 3);
        assertTrue(ledger.externalKeyUsed(address(venue), key));
        assertEq(child.activeTicketId(), 3);
        assertEq(child.activeExternalKey(), key);
        assertEq(child.requestEpoch(), 3);

        Binding.Evidence memory evidence;
        evidence.kind = Binding.Kind.START_EXECUTED;
        evidence.demandId = D;
        evidence.rootId = expected.rootId;
        evidence.actionKey = keccak256(abi.encode(address(controller), expected.rootId, IKeeperWorkRootLedger.Stage.START, 0));
        evidence.bindingHash = beforeFrame.bindingHash;
        evidence.ticketId = 3;
        evidence.externalKey = key;
        evidence.requestEpoch = 3;
        evidence.shares = expected.shares;
        evidence.principalBasis = expected.principalBasis;
        evidence.executingCaller = KEEPER;
        evidence.beforeHash = keccak256(abi.encode(uint256(2), uint256(2), balanceBefore, supplyBefore));
        evidence.afterHash = keccak256(abi.encode(ticket, uint256(3), uint256(3)));
        assertEq(keccak256(abi.encode(actual)), keccak256(abi.encode(evidence)));
        expected.phase = Binding.Phase.STARTED;
        expected.requestEpoch = 3;
        expected.ticketId = 3;
        expected.externalKey = key;
        expected.startEvidence = evidence;
        assertEq(keccak256(abi.encode(controller.demand(D))), keccak256(abi.encode(expected)));
        beforeFrame.hasActiveDemand = true;
        beforeFrame.activeDemandId = D;
        assertEq(keccak256(abi.encode(controller.localFrame())), keccak256(abi.encode(beforeFrame)));
        assertEq(_unrelatedHash(), unrelatedBefore);
        assertEq(_immutableHash(), immutableBefore);
        assertEq(_workHash(), workBefore);
        assertEq(child.balanceOf(address(controller)), balanceBefore - expected.shares);
        assertEq(child.totalSupply(), supplyBefore - expected.shares);
        assertEq(venue.balanceOf(address(child)), venueSharesBefore - expected.shares);
        assertEq(venue.totalSupply(), venueSharesBefore - expected.shares);
        assertEq(venue.pending(address(child)), expected.shares);
        assertEq(venue.unlock(address(child)), block.timestamp + venue.DELAY());
        assertEq(venue.requestCalls(), callsBefore + 1);
        assertEq(_assetHash(), assetsBefore);
        assertEq(_fastBindingStateHash(), _bindingStateHash(), "post-START aggregate observer matches slow reads");
    }

    function _assertRestored(bytes32 beforeHash) private {
        assertEq(_completeStateHash(), beforeHash, "outer failure restores all known binding/native/ledger facts");
        assertEq(observations, 0, "callback observation also rolls back");
        vm.expectRevert(abi.encodeWithSelector(AsyncExitLedger.TicketNotFound.selector, uint256(3)));
        ledger.ticket(3);
    }

    function _nextKey(uint256 epoch) private view returns (bytes32) {
        return keccak256(abi.encode(
            keccak256("membrane.scheduled-one-shot.external-key.v1"), block.chainid, address(child), address(venue), epoch
        ));
    }

    function _unrelatedHash() private view returns (bytes32) {
        return keccak256(abi.encode(
            controller.demand(EXECUTED), controller.demand(OBSERVED), controller.demand(QUEUED),
            controller.demand(bytes32(0)), controller.demand(ABSENT), ledger.ticket(1), ledger.ticket(2),
            ledger.externalKeyUsed(address(venue), _nextKey(1)), ledger.externalKeyUsed(address(venue), _nextKey(2))
        ));
    }

    function _bindingStateHash() private view returns (bytes32) {
        return keccak256(abi.encode(controller.localFrame(), controller.demand(D), _unrelatedHash()));
    }

    function _fastBindingStateHash() private view returns (bytes32) {
        bytes32[5] memory ids = [EXECUTED, OBSERVED, QUEUED, bytes32(0), ABSENT];
        uint256[2] memory tickets = [uint256(1), uint256(2)];
        bytes32[2] memory keys = [_nextKey(1), _nextKey(2)];
        return controller.observedBindingDigest(D, ids, tickets, keys);
    }

    function _immutableHash() private view returns (bytes32) {
        return keccak256(abi.encode(
            controller.authorizer(), controller.factory(), controller.venue(), controller.asset(), controller.child(),
            address(controller.work()), child.binding(), factory.isFactoryTerminal(address(child)),
            factory.terminalFor(child.configurationHash()), factory.terminalRuntimeCodehash(address(child)),
            ledger.vault(), controller.work().vault()
        ));
    }

    function _assetHash() private view returns (bytes32) {
        return keccak256(abi.encode(
            asset.totalSupply(), asset.balanceOf(address(this)), asset.balanceOf(address(controller)),
            asset.balanceOf(address(child)), asset.balanceOf(address(venue)), asset.balanceOf(KEEPER),
            asset.allowance(address(this), address(controller)), asset.allowance(address(controller), address(child)),
            asset.allowance(address(child), address(venue))
        ));
    }

    function _workHash() private view returns (bytes32 hash) {
        bytes32[5] memory ids = [D, EXECUTED, OBSERVED, QUEUED, bytes32(0)];
        for (uint256 i; i < ids.length; ++i) {
            bytes32 root = controller.demand(ids[i]).rootId;
            hash = keccak256(abi.encode(hash, controller.work().root(root),
                controller.work().action(root, IKeeperWorkRootLedger.Stage.START, 0),
                controller.work().action(root, IKeeperWorkRootLedger.Stage.FINALIZE, 0)));
        }
    }

    function _completeStateHash() private view returns (bytes32) {
        bytes32 native = keccak256(abi.encode(
            child.requestEpoch(), child.activeTicketId(), child.activeExternalKey(), child.totalSupply(),
            child.balanceOf(address(controller)), venue.totalSupply(), venue.balanceOf(address(child)),
            venue.pending(address(child)), venue.unlock(address(child)), venue.requestCalls(), ledger.ticketCount(),
            ledger.externalKeyUsed(address(venue), _nextKey(3))
        ));
        return keccak256(abi.encode(
            _bindingStateHash(), _immutableHash(), _assetHash(), _workHash(), native,
            controller.rejectAfterStart(), controller.rejectAfterFinalize(), venue.requestMalformed(),
            venue.requestMismatch(), venue.callbackTarget(), venue.callbackData(), venue.blocked(), venue.failure()
        ));
    }
}
