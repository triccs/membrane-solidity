// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {KeeperScheduledWorkBinding as Binding} from "../contracts/lib/KeeperScheduledWorkBinding.sol";
import {IAsyncExitLedger} from "../contracts/interfaces/IAsyncExitLedger.sol";
import {IKeeperWorkRootLedger} from "../contracts/interfaces/IKeeperWorkRootLedger.sol";
import {IScheduledOneShotVenue} from "../contracts/interfaces/IScheduledOneShotVenue.sol";
import {ScheduledOneShot4626} from "../contracts/vaults/ScheduledOneShot4626.sol";
import {ScheduledOneShot4626Factory} from "../contracts/vaults/ScheduledOneShot4626Factory.sol";
import {KeeperScheduledWorkExecutionHarness as Harness} from "./helpers/KeeperScheduledWorkExecutionHarness.sol";
import {SOSVenue} from "./ScheduledOneShot4626Family.t.sol";
import {BindingCallbackAsset} from "./KeeperScheduledWorkBinding.t.sol";

/// @notice Warmed, fixture-known FINALIZE frames; not EVM-to-Lean refinement or a gas-fit claim.
contract KeeperScheduledWorkFinalizeFrameTest is Test {
    bytes32 private constant D = keccak256("finalize-frame-target");
    bytes32 private constant EXECUTED = keccak256("old-executed");
    bytes32 private constant OBSERVED = keccak256("old-observed");
    bytes32 private constant QUEUED = keccak256("queued");
    bytes32 private constant ABSENT = keccak256("absent");
    address private constant KEEPER = address(0xBEEF);
    BindingCallbackAsset private asset;
    SOSVenue private venue;
    ScheduledOneShot4626Factory private factory;
    Harness private controller;
    ScheduledOneShot4626 private child;
    IAsyncExitLedger private ledger;
    bytes32 private expectedBinding;
    bytes32 private expectedPendingTicket;
    uint256 private expectedReceipt;
    uint256 private controllerAssetsBefore;
    uint32 private observations;
    uint32 private claimObservations;
    uint32 private payoutObservations;
    uint32 private blockedMutations;
    bool private attemptMutation;

    function setUp() public {
        vm.warp(1_000_000);
        asset = new BindingCallbackAsset();
        venue = new SOSVenue(asset);
        factory = new ScheduledOneShot4626Factory(keccak256("finalize-frame-family"), 1);
        controller = new Harness(address(factory), address(venue), address(asset));
        child = ScheduledOneShot4626(factory.createTerminal(address(controller), address(venue), address(asset)));
        controller.activate();
        ledger = IAsyncExitLedger(child.asyncExitLedger());
        asset.mint(address(this), 1000e18);
        asset.approve(address(controller), 1000e18);
        controller.fundAndDeposit(1000e18);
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

    function testFuzz_FinalizeFrameObservedAndConsumedWithExactSettlement(uint96 rawShares, uint96 rawBasis) public {
        uint256 shares = bound(uint256(rawShares), 1, 800e18);
        _prepare(shares, bound(uint256(rawBasis), 0, shares * 2));
        _assertSuccessfulFinalize();
    }

    function test_BlockedClaimCallbackMutationRestoresNestedFinalizeFrame() public {
        _prepare(450e18, 400e18);
        attemptMutation = true;
        _assertSuccessfulFinalize();
        assertEq(blockedMutations, 1);
    }

    function test_ZeroTerminalReceiptPreservesExactFinalizeFrame() public {
        _prepare(450e18, 400e18);
        venue.setZeroPayout(true);
        expectedReceipt = 0; // Real native settlement has no transfer callback in this path.
        _assertSuccessfulFinalize();
    }

    function test_MalformedNativeClaimRestoresCompleteFinalizeFrame() public {
        _prepare(450e18, 400e18);
        venue.setClaimFault(2);
        bytes32 beforeHash = _completeStateHash();
        vm.expectRevert(abi.encodeWithSelector(
            ScheduledOneShot4626.MalformedReturn.selector, IScheduledOneShotVenue.claim.selector, uint256(32)
        ));
        controller.finalize(D);
        _assertRestored(beforeHash);
        venue.setClaimFault(0);
        _assertSuccessfulFinalize();
    }

    function test_OuterFinalizePostCheckFailureRestoresCompleteFinalizeFrame() public {
        _prepare(450e18, 400e18);
        controller.setPostCheckFaults(false, true);
        bytes32 beforeHash = _completeStateHash();
        vm.expectRevert(Harness.InstrumentedPostCheck.selector);
        controller.finalize(D);
        _assertRestored(beforeHash);
        controller.setPostCheckFaults(false, false);
        _assertSuccessfulFinalize();
    }

    /// @dev Both real token transfers precede child receipt recording and settlement.
    function observeFinalizeFrame() external {
        assertEq(msg.sender, address(asset));
        bytes32 binding = _fastBindingHash();
        bytes32 pendingTicket = keccak256(abi.encode(ledger.ticket(3)));
        assertEq(binding, expectedBinding);
        assertEq(pendingTicket, expectedPendingTicket);
        assertEq(child.activeTicketId(), 3);
        assertEq(child.activeExternalKey(), _key(3));
        assertEq(child.requestEpoch(), 3);
        assertEq(ledger.ticketCount(), 3);
        assertEq(venue.pending(address(child)), 0);
        assertEq(venue.unlock(address(child)), 0);
        uint256 childAssets = asset.balanceOf(address(child));
        uint256 controllerAssets = asset.balanceOf(address(controller));
        bool duringClaim = childAssets == expectedReceipt && controllerAssets == controllerAssetsBefore;
        bool duringPayout = childAssets == 0 && controllerAssets == controllerAssetsBefore + expectedReceipt;
        assertTrue(duringClaim || duringPayout, "real claim/payout balance boundary");
        if (attemptMutation && duringClaim) {
            (bool ok, bytes memory reason) = address(controller).call(abi.encodeCall(Harness.finalize, (D)));
            assertFalse(ok);
            assertEq(reason, abi.encodeWithSelector(Binding.ReentrantWork.selector));
            assertEq(_fastBindingHash(), binding, "nested rejection preserves all known binding records");
            assertEq(keccak256(abi.encode(ledger.ticket(3))), pendingTicket);
            blockedMutations++;
        }
        // Count only fully checked callbacks. The boundary double swallows callback failures.
        if (duringClaim) claimObservations++;
        else payoutObservations++;
        observations++;
    }

    function _prepare(uint256 shares, uint256 basis) private {
        controller.admit(D, shares, basis);
        controller.start(D); // Ordinary, unarmed START, independent of START observer acceptance.
        vm.warp(venue.unlock(address(child)));
        Harness.LocalFrame memory frame = controller.localFrame();
        Binding.Flight memory empty;
        assertEq(keccak256(abi.encode(frame.flight)), keccak256(abi.encode(empty)));
        assertFalse(frame.entered);
        assertTrue(frame.hasActiveDemand);
        assertEq(frame.activeDemandId, D);
        IAsyncExitLedger.Ticket memory pending = ledger.ticket(3);
        assertEq(uint256(pending.state), uint256(IAsyncExitLedger.State.PENDING));
        assertEq(pending.cumulativeTerminalReceipts, 0);
        Binding.Demand memory started = controller.demand(D);
        assertEq(uint256(started.phase), uint256(Binding.Phase.STARTED));
        assertEq(started.shares, shares);
        assertEq(started.principalBasis, basis);
        frame.entered = true;
        frame.flight = Binding.Flight({
            demandId: D, operation: 2, epoch: child.requestEpoch(), ticketCount: ledger.ticketCount(),
            balance: 0, supply: 0, receipts: pending.cumulativeTerminalReceipts,
            beforeHash: keccak256(abi.encode(pending, child.requestEpoch(), ledger.ticketCount()))
        });
        expectedBinding = keccak256(abi.encode(frame, started, _unrelatedHash()));
        expectedPendingTicket = keccak256(abi.encode(pending));
        expectedReceipt = shares;
        controllerAssetsBefore = asset.balanceOf(address(controller));
        assertEq(_fastBindingHash(), _bindingHash());
        asset.arm(address(this), abi.encodeCall(this.observeFinalizeFrame, ()));
    }

    function _assertSuccessfulFinalize() private {
        Harness.LocalFrame memory frame = controller.localFrame();
        Binding.Demand memory demand = controller.demand(D);
        IAsyncExitLedger.Ticket memory ticket = ledger.ticket(3);
        bytes32 unrelated = _unrelatedHash();
        bytes32 immutableFacts = _immutableHash();
        bytes32 work = _workHash();
        bytes32 stableAssets = _stableAssetHash();
        bytes32 shares = _shareHash();
        bytes32 venueConfiguration = _venueConfigurationHash();
        uint256 venueAssets = asset.balanceOf(address(venue));
        bytes32 beforeHash = keccak256(abi.encode(ticket, child.requestEpoch(), ledger.ticketCount()));
        vm.prank(KEEPER);
        Binding.Evidence memory actual = controller.finalize(D);
        ticket.state = IAsyncExitLedger.State.SETTLED;
        ticket.cumulativeTerminalReceipts = expectedReceipt;
        ticket.lastProgressAt = uint64(block.timestamp);
        ticket.realizedYield = expectedReceipt > demand.principalBasis ? expectedReceipt - demand.principalBasis : 0;
        ticket.realizedLoss = demand.principalBasis > expectedReceipt ? demand.principalBasis - expectedReceipt : 0;
        assertEq(keccak256(abi.encode(ledger.ticket(3))), keccak256(abi.encode(ticket)));
        Binding.Evidence memory evidence;
        evidence.kind = Binding.Kind.FINALIZE_EXECUTED;
        evidence.demandId = D;
        evidence.rootId = demand.rootId;
        evidence.actionKey = keccak256(abi.encode(address(controller), demand.rootId, IKeeperWorkRootLedger.Stage.FINALIZE, 0));
        evidence.bindingHash = frame.bindingHash;
        evidence.ticketId = demand.ticketId;
        evidence.externalKey = demand.externalKey;
        evidence.requestEpoch = demand.requestEpoch;
        evidence.shares = demand.shares;
        evidence.principalBasis = demand.principalBasis;
        evidence.terminalReceipt = expectedReceipt;
        evidence.realizedYield = ticket.realizedYield;
        evidence.realizedLoss = ticket.realizedLoss;
        evidence.executingCaller = KEEPER;
        evidence.beforeHash = beforeHash;
        evidence.afterHash = keccak256(abi.encode(ticket, uint256(0), demand.requestEpoch));
        assertEq(keccak256(abi.encode(actual)), keccak256(abi.encode(evidence)));
        demand.phase = Binding.Phase.SETTLED_EXECUTED;
        demand.terminalEvidence = evidence;
        assertEq(keccak256(abi.encode(controller.demand(D))), keccak256(abi.encode(demand)));
        frame.hasActiveDemand = false;
        assertEq(keccak256(abi.encode(controller.localFrame())), keccak256(abi.encode(frame)));
        assertEq(_unrelatedHash(), unrelated);
        assertEq(_immutableHash(), immutableFacts);
        assertEq(_workHash(), work);
        assertEq(_stableAssetHash(), stableAssets);
        assertEq(_shareHash(), shares);
        assertEq(_venueConfigurationHash(), venueConfiguration);
        assertEq(asset.balanceOf(address(controller)), controllerAssetsBefore + expectedReceipt);
        assertEq(asset.balanceOf(address(venue)), venueAssets - expectedReceipt);
        assertEq(child.activeTicketId(), 0);
        assertEq(child.activeExternalKey(), bytes32(0));
        assertEq(child.requestEpoch(), 3);
        assertEq(ledger.ticketCount(), 3);
        assertEq(venue.pending(address(child)), 0);
        assertEq(venue.unlock(address(child)), 0);
        assertTrue(ledger.externalKeyUsed(address(venue), _key(3)));
        uint256 callbacksPerBoundary = expectedReceipt == 0 ? 0 : 1;
        assertEq(observations, callbacksPerBoundary * 2);
        assertEq(claimObservations, callbacksPerBoundary);
        assertEq(payoutObservations, callbacksPerBoundary);
        assertFalse(asset.blocked());
        assertEq(asset.failure(), bytes4(0), "a later callback must not mask an earlier failure");
        assertEq(_fastBindingHash(), _bindingHash());
    }

    function _assertRestored(bytes32 beforeHash) private {
        assertEq(_completeStateHash(), beforeHash);
        assertEq(observations, 0);
        assertEq(claimObservations, 0);
        assertEq(payoutObservations, 0);
        assertEq(blockedMutations, 0);
    }

    function _key(uint256 epoch) private view returns (bytes32) {
        return keccak256(abi.encode(
            keccak256("membrane.scheduled-one-shot.external-key.v1"), block.chainid, address(child), address(venue), epoch
        ));
    }

    function _unrelatedHash() private view returns (bytes32) {
        return keccak256(abi.encode(
            controller.demand(EXECUTED), controller.demand(OBSERVED), controller.demand(QUEUED),
            controller.demand(bytes32(0)), controller.demand(ABSENT), ledger.ticket(1), ledger.ticket(2),
            ledger.externalKeyUsed(address(venue), _key(1)), ledger.externalKeyUsed(address(venue), _key(2))
        ));
    }

    function _bindingHash() private view returns (bytes32) {
        return keccak256(abi.encode(controller.localFrame(), controller.demand(D), _unrelatedHash()));
    }

    function _fastBindingHash() private view returns (bytes32) {
        bytes32[5] memory ids = [EXECUTED, OBSERVED, QUEUED, bytes32(0), ABSENT];
        uint256[2] memory tickets = [uint256(1), uint256(2)];
        bytes32[2] memory keys = [_key(1), _key(2)];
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

    function _stableAssetHash() private view returns (bytes32) {
        return keccak256(abi.encode(
            asset.totalSupply(), asset.balanceOf(address(this)), asset.balanceOf(address(child)), asset.balanceOf(KEEPER),
            asset.allowance(address(this), address(controller)), asset.allowance(address(controller), address(child)),
            asset.allowance(address(child), address(venue))
        ));
    }

    function _shareHash() private view returns (bytes32) {
        return keccak256(abi.encode(
            child.totalSupply(), child.balanceOf(address(controller)), venue.totalSupply(), venue.balanceOf(address(child))
        ));
    }

    function _venueConfigurationHash() private view returns (bytes32) {
        return keccak256(abi.encode(
            venue.statusFault(), venue.claimFault(), venue.requestMalformed(), venue.requestMismatch(),
            venue.attemptReentry(), venue.reentryBlocked(), venue.zeroPayout(), venue.burnChildAssetOnRequest(),
            venue.burnActiveSharesOnClaim(), venue.shortBy()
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
            ledger.ticket(3), child.requestEpoch(), child.activeTicketId(), child.activeExternalKey(),
            ledger.ticketCount(), ledger.externalKeyUsed(address(venue), _key(3)), venue.pending(address(child)),
            venue.unlock(address(child)), venue.requestCalls(), venue.claimFault(), asset.balanceOf(address(controller)),
            asset.balanceOf(address(venue)), asset.callbackTarget(), asset.callbackData(), asset.blocked(), asset.failure()
        ));
        return keccak256(abi.encode(
            _bindingHash(), _immutableHash(), _stableAssetHash(), _shareHash(), _workHash(), _venueConfigurationHash(), native,
            controller.rejectAfterStart(), controller.rejectAfterFinalize()
        ));
    }
}
