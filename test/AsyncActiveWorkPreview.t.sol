// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {AsyncActiveWorkPreview as Preview} from "../contracts/vaults/AsyncActiveWorkPreview.sol";
import {ScheduledOneShot4626FamilyTest} from "./ScheduledOneShot4626Family.t.sol";
import {StreamingClaim4626FamilyTest} from "./StreamingClaim4626Family.t.sol";
import {CancellableStreaming4626FamilyTest} from "./CancellableStreaming4626Family.t.sol";
import {IntermediateSettlement4626FamilyTest} from "./IntermediateSettlement4626Family.t.sol";
import {PushStreaming4626FamilyTest} from "./PushStreaming4626Family.t.sol";
import {AuctionStreaming4626FamilyTest} from "./AuctionStreaming4626Family.t.sol";

/// Native adapters and their existing venue fixtures supply integration evidence.
/// The inherited family suites remain available; run only test_Preview* for this surface.
/// These are observations, never authenticated work roots, payout quotes, or execution guarantees.
abstract contract AsyncPreviewAssertions is Test {
    function _coolTicket(address ledgerAddress, uint256 ticketId, bytes32 externalKey) internal {
        // AsyncExitLedger: immutable VAULT uses no storage; ticketCount is slot 0,
        // and _tickets is mapping slot 1. Ticket packs into 19 storage words:
        // capabilities/state/venue share word 0, the three uint64 timestamps
        // share word 17, and attempts occupies word 18.
        bytes32 base = keccak256(abi.encode(ticketId, uint256(1)));
        assertEq(vm.load(ledgerAddress, bytes32(uint256(base) + 5)), externalKey, "actual ticket mapping location");
        for (uint256 offset; offset < 19; ++offset) {
            vm.coolSlot(ledgerAddress, bytes32(uint256(base) + offset));
        }
        // Include cold account access as on a first eth_call; cool() also resets
        // the account's other storage slots. Do not read the ticket after this.
        vm.cool(ledgerAddress);
    }

    function _unquoted(Preview.Result memory r) internal pure {
        assertFalse(r.yieldEstimateAvailable, "unavailable is distinct from estimated zero");
        assertEq(r.grossYieldEstimate, 0);
    }

    function _unknown(Preview.Result memory r) internal pure {
        assertEq(uint8(r.phase), uint8(Preview.Phase.UNKNOWN));
        assertEq(r.target, address(0));
        assertEq(uint8(r.action), uint8(Preview.Action.NONE));
        assertEq(r.actionAmount, 0);
        assertEq(r.stateVersion, bytes32(0), "incomplete observation has no version");
        _unquoted(r);
    }

    function _idle(Preview.Result memory r, uint8 family) internal pure {
        assertEq(r.decoderFamily, family);
        assertEq(uint8(r.phase), uint8(Preview.Phase.WAITING));
        assertEq(uint8(r.reason), uint8(Preview.Reason.NO_ACTIVE_WORK));
        assertEq(r.target, address(0));
        assertEq(r.ticketId, 0);
        assertTrue(r.stateVersion != bytes32(0));
        assertEq(uint8(r.action), uint8(Preview.Action.NONE));
        assertEq(r.actionAmount, 0);
        _unquoted(r);
    }

    function _action(Preview.Result memory r, address adapter, Preview.Action action, uint256 amount) internal pure {
        assertEq(r.target, adapter, "only adapter is an action target");
        assertEq(uint8(r.action), uint8(action), "observational candidate action");
        assertEq(r.actionAmount, amount, "only aggregate conversion uses an amount");
        assertTrue(r.stateVersion != bytes32(0));
        _unquoted(r);
    }
}

contract AsyncPreviewScheduledTest is ScheduledOneShot4626FamilyTest, AsyncPreviewAssertions {
    function test_PreviewScheduled_ColdTicketRead() public {
        Preview p = new Preview();
        terminal.deposit(100e18, address(this));
        (uint256 ticket, bytes32 key) = terminal.requestExit(40e18, 40e18);
        _coolTicket(address(ledger), ticket, key);
        Preview.Result memory cold = p.previewScheduled(address(terminal));
        assertEq(uint8(cold.phase), uint8(Preview.Phase.WAITING));
        assertTrue(cold.stateVersion != bytes32(0));
        assertEq(abi.encode(cold), abi.encode(p.previewScheduled(address(terminal))));
    }

    function test_PreviewScheduled_NoWorkAndMaturityThresholdVersion() public {
        Preview p = new Preview();
        _idle(p.previewScheduled(address(terminal)), 1);
        terminal.deposit(100e18, address(this));
        (uint256 ticket, bytes32 key) = terminal.requestExit(40e18, 35e18);
        uint256 unlockAt = venue.unlock(address(terminal));
        Preview.Result memory early = p.previewScheduled(address(terminal));
        assertEq(uint8(early.phase), uint8(Preview.Phase.WAITING));
        assertEq(early.ticketId, ticket);
        assertEq(early.workKey, key);
        assertEq(early.notBefore, unlockAt);
        _unquoted(early);
        vm.warp(unlockAt - 1);
        vm.roll(block.number + 100);
        assertEq(p.previewScheduled(address(terminal)).stateVersion, early.stateVersion);
        vm.warp(unlockAt);
        Preview.Result memory mature = p.previewScheduled(address(terminal));
        assertEq(uint8(mature.phase), uint8(Preview.Phase.CALLABLE));
        assertEq(uint8(mature.reason), uint8(Preview.Reason.PRIVATE_SNAPSHOT_UNAVAILABLE));
        assertTrue(mature.stateVersion != early.stateVersion);
        _action(mature, address(terminal), Preview.Action.FINALIZE_EXIT, 0);
        vm.warp(unlockAt + 123);
        assertEq(p.previewScheduled(address(terminal)).stateVersion, mature.stateVersion);
    }

    function test_PreviewScheduled_FaultAndRuntimeReplacementAreUnknown() public {
        Preview p = new Preview();
        terminal.deposit(100e18, address(this));
        terminal.requestExit(40e18, 40e18);
        venue.setStatusFault(1);
        _unknown(p.previewScheduled(address(terminal)));
        venue.setStatusFault(3);
        _unknown(p.previewScheduled(address(terminal)));
        venue.setStatusFault(0);
        vm.etch(address(venue), hex"00");
        Preview.Result memory r = p.previewScheduled(address(terminal));
        _unknown(r);
        assertEq(uint8(r.reason), uint8(Preview.Reason.RUNTIME_CHANGED));
    }
}

contract AsyncPreviewStreamingTest is StreamingClaim4626FamilyTest, AsyncPreviewAssertions {
    function test_PreviewStreaming_ColdTicketRead() public {
        Preview p = new Preview();
        terminal.deposit(100e18, address(this));
        (uint256 ticket, bytes32 key,) = terminal.requestExit(40e18, 40e18);
        _coolTicket(address(ledger), ticket, key);
        Preview.Result memory cold = p.previewStreaming(address(terminal));
        assertEq(uint8(cold.phase), uint8(Preview.Phase.CALLABLE));
        assertTrue(cold.stateVersion != bytes32(0));
        assertEq(abi.encode(cold), abi.encode(p.previewStreaming(address(terminal))));
    }

    function test_PreviewStreaming_NoWorkAndCallableDoesNotProveClaimability() public {
        Preview p = new Preview();
        _idle(p.previewStreaming(address(terminal)), 2);
        terminal.deposit(100e18, address(this));
        (uint256 ticket, bytes32 key,) = terminal.requestExit(40e18, 35e18);
        Preview.Result memory r = p.previewStreaming(address(terminal));
        assertEq(uint8(r.phase), uint8(Preview.Phase.CALLABLE));
        assertEq(uint8(r.reason), uint8(Preview.Reason.CLAIMABILITY_UNAVAILABLE));
        assertEq(r.ticketId, ticket);
        assertEq(r.workKey, key);
        _action(r, address(terminal), Preview.Action.PROGRESS_EXIT, 0);
        vm.warp(block.timestamp + 1000);
        vm.roll(block.number + 1000);
        assertEq(p.previewStreaming(address(terminal)).stateVersion, r.stateVersion);
        venue.setClaimFault(1);
        assertEq(uint8(p.previewStreaming(address(terminal)).phase), uint8(Preview.Phase.CALLABLE));
        vm.expectRevert();
        terminal.progressExit();
        assertEq(terminal.activeTicketId(), ticket, "failed execution preserves work");
    }

    function test_PreviewStreaming_NativeMismatchAndMalformedBooleanFailClosed() public {
        Preview p = new Preview();
        terminal.deposit(100e18, address(this));
        (,, uint256 requestId) = terminal.requestExit(40e18, 40e18);
        venue.distort(address(terminal), requestId, 39e18, false);
        Preview.Result memory mismatch = p.previewStreaming(address(terminal));
        _unknown(mismatch);
        assertEq(uint8(mismatch.reason), uint8(Preview.Reason.NATIVE_STATE_MISMATCH));
        venue.distort(address(terminal), requestId, 40e18, false);
        venue.setStatusFault(4);
        _unknown(p.previewStreaming(address(terminal)));
    }
}

contract AsyncPreviewCancellableTest is CancellableStreaming4626FamilyTest, AsyncPreviewAssertions {
    function test_PreviewCancellable_ColdTicketRead() public {
        Preview p = new Preview();
        (uint256 ticket, bytes32 key,) = terminal.requestExit(40e18, 40e18);
        _coolTicket(address(ledger), ticket, key);
        Preview.Result memory cold = p.previewCancellable(address(terminal));
        assertEq(uint8(cold.phase), uint8(Preview.Phase.CALLABLE));
        assertTrue(cold.stateVersion != bytes32(0));
        assertEq(abi.encode(cold), abi.encode(p.previewCancellable(address(terminal))));
    }

    function test_PreviewCancellable_NoWorkAndOnlyPermissionlessProgress() public {
        Preview p = new Preview();
        _idle(p.previewCancellable(address(terminal)), 3);
        (uint256 ticket, bytes32 key,) = terminal.requestExit(40e18, 35e18);
        Preview.Result memory r = p.previewCancellable(address(terminal));
        assertEq(uint8(r.phase), uint8(Preview.Phase.CALLABLE));
        assertEq(uint8(r.reason), uint8(Preview.Reason.CLAIMABILITY_UNAVAILABLE));
        assertEq(r.ticketId, ticket);
        assertEq(r.workKey, key);
        _action(r, address(terminal), Preview.Action.PROGRESS_EXIT, 0);
        venue.configureFaults(0, 1, 0, 0);
        assertEq(uint8(p.previewCancellable(address(terminal)).phase), uint8(Preview.Phase.CALLABLE));
        vm.prank(KEEPER);
        vm.expectRevert();
        terminal.progressExit();
    }

    function test_PreviewCancellable_BoundedReadsAndInvalidEnumFailClosed() public {
        Preview p = new Preview();
        terminal.requestExit(40e18, 40e18);
        for (uint8 fault = 1; fault <= 5; ++fault) {
            // Includes reverting, gas grief, short, invalid enum and oversized return data.
            venue.configureFaults(0, 0, 0, fault);
            _unknown(p.previewCancellable{gas: 800_000}(address(terminal)));
        }
        venue.configureFaults(0, 0, 0, 0);
        assertEq(uint8(p.previewCancellable(address(terminal)).phase), uint8(Preview.Phase.CALLABLE));
    }
}

contract AsyncPreviewIntermediateTest is IntermediateSettlement4626FamilyTest, AsyncPreviewAssertions {
    function test_PreviewIntermediate_ControllerTokenReadFaultsInClaimAndConversion() public {
        Preview p = new Preview();
        terminal.deposit(100e18, address(this));
        terminal.requestExit(40e18, 40e18);
        _controllerBalanceFaults(p);
        terminal.claimIntermediate();
        assertTrue(terminal.nativeTerminal());
        assertEq(terminal.activeOutstandingIntermediate(), 40e18);
        _controllerBalanceFaults(p);
    }

    function _controllerBalanceFaults(Preview p) private {
        address[2] memory tokens = [address(terminalAsset), address(intermediateAsset)];
        bytes memory query = abi.encodeWithSignature("balanceOf(address)", address(this));
        for (uint256 i; i < tokens.length; ++i) {
            // Boundary faults on real ERC20 getters, scoped to the controller:
            // adapter balances and native status remain available and unchanged.
            vm.mockCallRevert(tokens[i], query, hex"01");
            _unknown(p.previewIntermediate(address(terminal)));
            vm.clearMockedCalls();
            vm.mockCall(tokens[i], query, hex"01");
            _unknown(p.previewIntermediate(address(terminal)));
            vm.clearMockedCalls();
        }
        assertEq(uint8(p.previewIntermediate(address(terminal)).phase), uint8(Preview.Phase.CALLABLE));
    }

    function test_PreviewIntermediate_ColdTicketRead() public {
        Preview p = new Preview();
        terminal.deposit(100e18, address(this));
        (uint256 ticket, bytes32 key,) = terminal.requestExit(40e18, 40e18);
        _coolTicket(address(ledger), ticket, key);
        Preview.Result memory cold = p.previewIntermediate(address(terminal));
        assertEq(uint8(cold.phase), uint8(Preview.Phase.CALLABLE));
        assertTrue(cold.stateVersion != bytes32(0));
        assertEq(abi.encode(cold), abi.encode(p.previewIntermediate(address(terminal))));
    }

    function test_PreviewIntermediate_NoWorkClaimThenFullOutstandingConversion() public {
        Preview p = new Preview();
        _idle(p.previewIntermediate(address(terminal)), 4);
        terminal.deposit(100e18, address(this));
        (uint256 ticket, bytes32 key,) = terminal.requestExit(60e18, 55e18);
        Preview.Result memory claim = p.previewIntermediate(address(terminal));
        assertEq(uint8(claim.phase), uint8(Preview.Phase.CALLABLE));
        _action(claim, address(terminal), Preview.Action.CLAIM_INTERMEDIATE, 0);
        venue.configureClaim(20e18, false, false);
        terminal.claimIntermediate();
        assertFalse(terminal.nativeTerminal());
        assertEq(terminal.activeOutstandingIntermediate(), 20e18);
        _action(p.previewIntermediate(address(terminal)), address(terminal), Preview.Action.CLAIM_INTERMEDIATE, 0);
        terminal.claimIntermediate();
        terminal.claimIntermediate();
        assertTrue(terminal.nativeTerminal());
        assertEq(terminal.activeOutstandingIntermediate(), 60e18);
        assertEq(intermediateAsset.balanceOf(address(terminal)), 60e18);
        Preview.Result memory conversion = p.previewIntermediate(address(terminal));
        assertEq(uint8(conversion.phase), uint8(Preview.Phase.CALLABLE));
        assertEq(conversion.ticketId, ticket);
        assertEq(conversion.workKey, key);
        assertTrue(conversion.stateVersion != claim.stateVersion);
        _action(conversion, address(terminal), Preview.Action.CONVERT_INTERMEDIATE, 60e18);
        uint256 beforeController = terminalAsset.balanceOf(address(this));
        (bool ok,) =
            conversion.target.call(abi.encodeWithSignature("convertIntermediate(uint256)", conversion.actionAmount));
        assertTrue(ok);
        assertEq(terminal.activeTicketId(), 0);
        assertEq(intermediateAsset.balanceOf(address(terminal)), 0);
        assertEq(terminalAsset.balanceOf(address(this)) - beforeController, 60e18);
    }

    function test_PreviewIntermediate_InsufficientPhysicalInputAndBindingFailClosed() public {
        Preview p = new Preview();
        terminal.deposit(100e18, address(this));
        terminal.requestExit(40e18, 40e18);
        terminal.claimIntermediate();
        assertEq(terminal.activeOutstandingIntermediate(), 40e18);
        intermediateAsset.confiscate(address(terminal), 1);
        _unknown(p.previewIntermediate(address(terminal)));
        intermediateAsset.mint(address(terminal), 1);
        assertEq(uint8(p.previewIntermediate(address(terminal)).phase), uint8(Preview.Phase.CALLABLE));
        vm.mockCall(address(converter), abi.encodeWithSignature("inputAsset()"), abi.encode(address(terminalAsset)));
        _unknown(p.previewIntermediate(address(terminal)));
    }

    function test_PreviewIntermediate_CallableObservationCanStillRevertDuringExecution() public {
        Preview p = new Preview();
        terminal.deposit(100e18, address(this));
        terminal.requestExit(40e18, 40e18);
        terminal.claimIntermediate();
        Preview.Result memory r = p.previewIntermediate(address(terminal));
        assertEq(uint8(r.phase), uint8(Preview.Phase.CALLABLE));
        converter.configureFault(1, 0, 0);
        (bool ok,) = r.target.call(abi.encodeWithSignature("convertIntermediate(uint256)", r.actionAmount));
        assertFalse(ok, "CALLABLE cannot observe converter's hidden execution fault");
        assertEq(terminal.activeOutstandingIntermediate(), 40e18);
        assertEq(intermediateAsset.balanceOf(address(terminal)), 40e18);
    }
}

contract AsyncPreviewPushTest is PushStreaming4626FamilyTest, AsyncPreviewAssertions {
    function test_PreviewPush_ColdTicketRead() public {
        Preview p = new Preview();
        (uint256 ticket,,,) = terminal.requestExit(40e18, 40e18);
        bytes32 key = ledger.ticket(ticket).externalKey;
        _coolTicket(address(ledger), ticket, key);
        Preview.Result memory cold = p.previewPush(address(terminal));
        assertEq(uint8(cold.phase), uint8(Preview.Phase.WAITING));
        assertTrue(cold.stateVersion != bytes32(0));
        assertEq(abi.encode(cold), abi.encode(p.previewPush(address(terminal))));
    }

    function test_PreviewPush_NoWorkUnchangedThenObjectiveReceiptProgress() public {
        Preview p = new Preview();
        _idle(p.previewPush(address(terminal)), 5);
        (uint256 ticket, uint256 id,,) = terminal.requestExit(60e18, 55e18);
        Preview.Result memory waiting = p.previewPush(address(terminal));
        assertEq(uint8(waiting.phase), uint8(Preview.Phase.WAITING));
        assertEq(uint8(waiting.reason), uint8(Preview.Reason.NO_OBJECTIVE_PROGRESS));
        assertEq(waiting.workKey, ledger.ticket(ticket).externalKey);
        assertEq(uint8(waiting.action), uint8(Preview.Action.NONE));
        assertEq(waiting.actionAmount, 0);
        vm.warp(block.timestamp + 10 days);
        vm.roll(block.number + 500);
        assertEq(p.previewPush(address(terminal)).stateVersion, waiting.stateVersion);
        venue.push(address(terminal), id, 20e18, 20e18, 40e18, false);
        Preview.Result memory ready = p.previewPush(address(terminal));
        assertEq(uint8(ready.phase), uint8(Preview.Phase.READY));
        assertTrue(ready.stateVersion != waiting.stateVersion);
        _action(ready, address(terminal), Preview.Action.CHECKPOINT_EXIT, 0);
        uint256 beforeController = asset.balanceOf(address(this));
        (bool ok,) = ready.target.call(abi.encodeWithSignature("checkpointExit()"));
        assertTrue(ok);
        assertEq(asset.balanceOf(address(this)) - beforeController, 20e18);
        assertEq(terminal.activeRemainingUnits(), 40e18);
        assertEq(uint8(p.previewPush(address(terminal)).phase), uint8(Preview.Phase.WAITING));
    }

    function test_PreviewPush_ZeroPaymentProgressAndUnfundedCounter() public {
        Preview p = new Preview();
        (, uint256 id,,) = terminal.requestExit(40e18, 40e18);
        venue.push(address(terminal), id, 0, 0, 30e18, false);
        Preview.Result memory lossProgress = p.previewPush(address(terminal));
        assertEq(uint8(lossProgress.phase), uint8(Preview.Phase.READY));
        _unquoted(lossProgress);
        venue.distort(address(terminal), id, 30e18, 10e18, false);
        _unknown(p.previewPush(address(terminal)));
        venue.distort(address(terminal), id, 41e18, 0, false);
        _unknown(p.previewPush(address(terminal)));
    }

    function test_PreviewPush_ReadyIsObservationNotExecutionGuarantee() public {
        Preview p = new Preview();
        (, uint256 id,,) = terminal.requestExit(40e18, 40e18);
        venue.push(address(terminal), id, 10e18, 10e18, 30e18, false);
        // Transfer policy is hidden from the preview's public observation set.
        asset.setTaxed(true);
        Preview.Result memory r = p.previewPush(address(terminal));
        assertEq(uint8(r.phase), uint8(Preview.Phase.READY));
        _action(r, address(terminal), Preview.Action.CHECKPOINT_EXIT, 0);
        uint256 controllerBefore = asset.balanceOf(address(this));
        uint256 childBefore = asset.balanceOf(address(terminal));
        (bool ok,) = r.target.call(abi.encodeWithSignature("checkpointExit()"));
        assertFalse(ok);
        assertEq(asset.balanceOf(address(this)), controllerBefore);
        assertEq(asset.balanceOf(address(terminal)), childBefore);
        assertEq(terminal.activeRemainingUnits(), 40e18);
    }
}

contract AsyncPreviewAuctionTest is AuctionStreaming4626FamilyTest, AsyncPreviewAssertions {
    function test_PreviewAuction_DepletedInertBalanceDoesNotPreventUnchangedRekick() public {
        Preview p = new Preview();
        venue.rawTransfer(address(terminal), 7e18);
        (uint256 ticket, bytes32 root, bytes32 firstAttempt,,) = terminal.startExit(40e18, 40e18);
        assertEq(terminal.inertTerminalBalance(), 7e18);
        // This plain ERC20 fixture cannot naturally lose an adapter's balance.
        // Inject exogenous balance erosion to test the observable boundary; it
        // models token confiscation/rebasing rather than a canonical adapter action.
        deal(address(asset), address(terminal), 0);
        vm.warp(terminal.activeDeadline());
        Preview.Result memory r = p.previewAuction(address(terminal));
        assertEq(uint8(r.phase), uint8(Preview.Phase.READY));
        _action(r, address(terminal), Preview.Action.REKICK_EXIT, 0);
        uint256 controllerBefore = asset.balanceOf(address(this));
        (uint256 actualTicket, bytes32 actualRoot, bytes32 nextAttempt) = terminal.rekickExit();
        assertEq(actualTicket, ticket);
        assertEq(actualRoot, root);
        assertTrue(nextAttempt != firstAttempt);
        assertEq(asset.balanceOf(address(terminal)), 0);
        assertEq(asset.balanceOf(address(this)), controllerBefore);
        assertEq(terminal.inertTerminalBalance(), 7e18);
        assertEq(terminal.activeRemainingUnits(), 40e18);
        assertEq(ledger.ticket(ticket).attempts, 2);
    }

    function test_PreviewAuction_RekickRequiresLedgerStalenessAndCapability() public {
        Preview p = new Preview();
        (uint256 ticket,,,,) = terminal.startExit(40e18, 40e18);
        vm.warp(terminal.activeDeadline());
        assertEq(uint8(p.previewAuction(address(terminal)).phase), uint8(Preview.Phase.READY));
        // Canonical AuctionStreaming4626 opens these fields consistently. These
        // deliberately impossible canonical states probe the independent ledger
        // boundary: adapter expiry alone must never establish a READY rekick.
        bytes32 base = keccak256(abi.encode(ticket, uint256(1)));
        bytes32 timestampsSlot = bytes32(uint256(base) + 17);
        bytes32 originalTimes = vm.load(address(ledger), timestampsSlot);
        uint256 staleMask = uint256(type(uint64).max) << 128;
        uint256 withoutStale = uint256(originalTimes) & ~staleMask;
        assertEq(uint64(uint256(originalTimes) >> 128), terminal.activeDeadline());

        vm.store(address(ledger), timestampsSlot, bytes32(withoutStale | ((block.timestamp + 1) << 128)));
        _assertLedgerBlocksRekick(p);
        vm.store(address(ledger), timestampsSlot, bytes32(withoutStale));
        _assertLedgerBlocksRekick(p);
        vm.store(address(ledger), timestampsSlot, originalTimes);

        bytes32 originalHeader = vm.load(address(ledger), base);
        assertTrue((uint8(uint256(originalHeader)) & 0x08) != 0);
        vm.store(address(ledger), base, bytes32(uint256(originalHeader) & ~uint256(0x08)));
        _assertLedgerBlocksRekick(p);
        vm.store(address(ledger), base, originalHeader);
        assertEq(uint8(p.previewAuction(address(terminal)).phase), uint8(Preview.Phase.READY));
    }

    function _assertLedgerBlocksRekick(Preview p) private {
        Preview.Result memory r = p.previewAuction(address(terminal));
        assertTrue(r.phase != Preview.Phase.READY);
        assertEq(uint8(r.action), uint8(Preview.Action.NONE));
        assertEq(r.actionAmount, 0);
        bytes32 previousAttempt = terminal.activeAttemptId();
        vm.expectRevert();
        terminal.rekickExit();
        assertEq(terminal.activeAttemptId(), previousAttempt);
    }

    function test_PreviewAuction_ColdTicketRead() public {
        Preview p = new Preview();
        (uint256 ticket,,,,) = terminal.startExit(40e18, 40e18);
        bytes32 key = ledger.ticket(ticket).externalKey;
        _coolTicket(address(ledger), ticket, key);
        Preview.Result memory cold = p.previewAuction(address(terminal));
        assertEq(uint8(cold.phase), uint8(Preview.Phase.WAITING));
        assertTrue(cold.stateVersion != bytes32(0));
        assertEq(abi.encode(cold), abi.encode(p.previewAuction(address(terminal))));
    }

    function test_PreviewAuction_NoWorkDeadlineRekickAndCheckpointPreference() public {
        Preview p = new Preview();
        _idle(p.previewAuction(address(terminal)), 6);
        (, bytes32 root, bytes32 attempt,,) = terminal.startExit(60e18, 55e18);
        Preview.Result memory waiting = p.previewAuction(address(terminal));
        assertEq(uint8(waiting.phase), uint8(Preview.Phase.WAITING));
        assertEq(waiting.workKey, attempt);
        uint256 deadline = terminal.activeDeadline();
        assertEq(waiting.notBefore, deadline);
        vm.warp(deadline - 1);
        vm.roll(block.number + 500);
        assertEq(p.previewAuction(address(terminal)).stateVersion, waiting.stateVersion);
        vm.warp(deadline);
        Preview.Result memory expired = p.previewAuction(address(terminal));
        assertEq(uint8(expired.phase), uint8(Preview.Phase.READY));
        _action(expired, address(terminal), Preview.Action.REKICK_EXIT, 0);
        assertTrue(expired.stateVersion != waiting.stateVersion);
        vm.warp(deadline + 100);
        assertEq(p.previewAuction(address(terminal)).stateVersion, expired.stateVersion);
        venue.push(address(terminal), root, 20e18, 20e18, 40e18, false);
        Preview.Result memory progressed = p.previewAuction(address(terminal));
        assertEq(uint8(progressed.phase), uint8(Preview.Phase.READY));
        _action(progressed, address(terminal), Preview.Action.CHECKPOINT_EXIT, 0);
        assertTrue(progressed.stateVersion != expired.stateVersion);
    }

    function test_PreviewAuction_MismatchedAttemptUnfundedCounterAndBadStatus() public {
        Preview p = new Preview();
        (, bytes32 root, bytes32 attempt,,) = terminal.startExit(40e18, 40e18);
        uint64 deadline = terminal.activeDeadline();
        venue.distort(address(terminal), root, bytes32(uint256(7)), 40e18, 0, deadline, false);
        _unknown(p.previewAuction(address(terminal)));
        venue.distort(address(terminal), root, attempt, 30e18, 10e18, deadline, false);
        _unknown(p.previewAuction(address(terminal)));
        venue.distort(address(terminal), root, attempt, 40e18, 0, deadline, false);
        venue.setStatusFault(4);
        _unknown(p.previewAuction(address(terminal)));
    }
}

contract AsyncPreviewReadBoundaryTest is AsyncPreviewAssertions {
    function test_PreviewExplicitDecoderNoCodeAndMalformedAdapterReads() public {
        Preview p = new Preview();
        address arbitrary = address(0x12345);
        _unknown(p.previewScheduled(arbitrary));
        _unknown(p.previewStreaming(arbitrary));
        _unknown(p.previewCancellable(arbitrary));
        _unknown(p.previewIntermediate(arbitrary));
        _unknown(p.previewPush(arbitrary));
        _unknown(p.previewAuction(arbitrary));
        // Fault injection targets actual read selectors; no fictitious adapter interface.
        vm.etch(arbitrary, hex"00");
        vm.mockCall(arbitrary, abi.encodeWithSignature("activeTicketId()"), hex"01");
        _unknown(p.previewPush(arbitrary));
        vm.mockCall(arbitrary, abi.encodeWithSignature("activeTicketId()"), new bytes(4096));
        _unknown(p.previewPush(arbitrary));
    }
}
