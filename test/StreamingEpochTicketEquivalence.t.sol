// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {SCToken, SCVenue, SCRawDeployer} from "./StreamingClaim4626Family.t.sol";
import {IAsyncExitLedger} from "../contracts/interfaces/IAsyncExitLedger.sol";
import {AsyncExitLedger} from "../contracts/vaults/AsyncExitLedger.sol";
import {StreamingClaim4626} from "../contracts/vaults/StreamingClaim4626.sol";
import {StreamingClaim4626Factory} from "../contracts/vaults/StreamingClaim4626Factory.sol";

/// @notice Streaming-only characterization of the existing epoch mirror.
/// @dev Real factory/terminal/ledger; imported venue fixture, no inherited suite.
///      Does not prove a production substitution or live venue conformance.
contract StreamingEpochTicketEquivalenceTest is Test {
    bytes32 internal constant DOMAIN = keccak256("membrane.streaming-claim.external-key.v1");
    SCToken internal asset;
    SCVenue internal venue;
    StreamingClaim4626Factory internal factory;
    StreamingClaim4626 internal terminal;
    IAsyncExitLedger internal ledger;

    function setUp() public {
        asset = new SCToken();
        venue = new SCVenue(asset);
        factory = new StreamingClaim4626Factory(keccak256("streaming-claim-test"), 1);
        terminal = StreamingClaim4626(factory.createTerminal(address(this), address(venue), address(asset)));
        ledger = IAsyncExitLedger(terminal.asyncExitLedger());
        asset.mint(address(this), 1000e18);
        asset.approve(address(terminal), type(uint256).max);
        terminal.deposit(1000e18, address(this));
    }

    /// @dev Independent viability witness: no epoch, key formula or mirror checks.
    function test_OrdinaryPartialLifecycleViabilityWithoutMirrorAssertion() public {
        (uint256 id,, uint256 nativeId) = terminal.requestExit(10e18, 10e18);
        venue.setClaimStep(3e18);
        for (uint256 i; i < 4; ++i) {
            uint256 beforeBalance = asset.balanceOf(address(this));
            (uint256 ticket, uint256 request, uint256 received, bool done) = terminal.progressExit();
            assertEq(ticket, id);
            assertEq(request, nativeId);
            assertEq(received, i == 3 ? 1e18 : 3e18);
            assertEq(asset.balanceOf(address(this)) - beforeBalance, received);
            assertEq(done, i == 3);
        }
        assertEq(asset.balanceOf(address(this)), 10e18);
        assertEq(asset.balanceOf(address(terminal)), 0);
        assertEq(uint8(ledger.ticket(id).state), uint8(IAsyncExitLedger.State.SETTLED));
    }

    function test_RepeatedPartialCyclesPreserveTicketAndPriorKeys() public {
        _assertCounts(0);
        bytes32 firstKey;
        venue.setNextRequestId(41); // Native request IDs are not ledger IDs.
        for (uint256 cycle = 1; cycle <= 4; ++cycle) {
            (uint256 id, bytes32 key, uint256 nativeId) = _request(10e18, cycle);
            if (cycle == 1) firstKey = key;
            else assertNotEq(key, firstKey);
            assertEq(nativeId, 40 + cycle);
            venue.setClaimStep(3e18);
            vm.warp(block.timestamp + 37 days);
            _progress(id, nativeId, key, 3e18, 7e18, false);
            _progress(id, nativeId, key, 3e18, 4e18, false);
            _progress(id, nativeId, key, 3e18, 1e18, false);
            _progress(id, nativeId, key, 1e18, 0, true);
            assertEq(ledger.ticket(1).externalKey, firstKey);
            assertTrue(ledger.externalKeyUsed(address(venue), firstKey));
        }
        assertEq(terminal.progressIndex(), 16);
    }

    function test_ZeroReceiptNativeProgressAndFinalLossPreserveIdentity() public {
        (uint256 id, bytes32 key, uint256 nativeId) = _request(10e18, 1);
        venue.setClaimStep(3e18);
        venue.setZeroPayout(true);
        _progress(id, nativeId, key, 0, 7e18, false);
        _progress(id, nativeId, key, 0, 4e18, false);
        venue.setZeroPayout(false);
        venue.setClaimStep(0);
        _progress(id, nativeId, key, 4e18, 0, true);
        assertEq(asset.balanceOf(address(this)), 4e18);
        assertEq(ledger.ticket(id).realizedLoss, 6e18);
        assertEq(ledger.ticket(id).realizedYield, 0);
        _request(1e18, 2);
    }

    function test_RequestFailuresRollBackBeforeRetry() public {
        _assertCounts(0);
        venue.setRequestMalformed(true);
        vm.expectRevert();
        terminal.requestExit(10e18, 10e18);
        _assertEmptyRequestRollback();
        venue.setRequestMalformed(false);
        venue.setImmediateRequestReceipt(true);
        vm.expectRevert();
        terminal.requestExit(10e18, 10e18);
        _assertEmptyRequestRollback();
        venue.setImmediateRequestReceipt(false);
        venue.setStatusFault(4);
        vm.expectRevert();
        terminal.requestExit(10e18, 10e18);
        _assertEmptyRequestRollback();
        venue.setStatusFault(0);
        _request(10e18, 1);
    }

    function test_LedgerOpenFailureRollsBackEpochAndNativeRequest() public {
        uint256 originalTime = vm.getBlockTimestamp();
        uint256 overflowTime = uint256(type(uint64).max) + 1;
        vm.warp(overflowTime);
        vm.expectRevert(abi.encodeWithSelector(AsyncExitLedger.TimestampOverflow.selector, overflowTime));
        terminal.requestExit(10e18, 10e18);
        _assertEmptyRequestRollback();
        vm.warp(originalTime);
        _request(10e18, 1);
    }

    function test_FailedProgressRestoresPartialReceiptsAndSameKey() public {
        (uint256 id, bytes32 key, uint256 nativeId) = _request(10e18, 1);
        venue.setClaimStep(3e18);
        _progress(id, nativeId, key, 3e18, 7e18, false);
        for (uint8 fault = 1; fault <= 4; ++fault) {
            venue.setClaimFault(fault);
            vm.expectRevert();
            terminal.progressExit();
            _assertPartialRollback(id, nativeId, key);
        }
        venue.setClaimFault(0);
        venue.setNoNativeProgress(true);
        vm.expectRevert(StreamingClaim4626.NoObjectiveProgress.selector);
        terminal.progressExit();
        _assertPartialRollback(id, nativeId, key);
        venue.setNoNativeProgress(false);
        venue.setPostStatusFault(4);
        vm.expectRevert();
        terminal.progressExit();
        _assertPartialRollback(id, nativeId, key);
        assertEq(venue.statusFault(), 0);
        venue.setPostStatusFault(0);
        // Taxing either leg must restore native progress and both physical legs.
        asset.setTaxed(true);
        vm.expectRevert();
        terminal.progressExit();
        _assertPartialRollback(id, nativeId, key);
        asset.setTaxed(false);
        venue.setClaimStep(0);
        asset.setTaxed(true);
        vm.expectRevert();
        terminal.progressExit(); // Also roll back ledger settlement and active-key clearing.
        _assertPartialRollback(id, nativeId, key);
        asset.setTaxed(false);
        _progress(id, nativeId, key, 7e18, 0, true);
        _request(5e18, 2);
    }

    function test_ActiveRequestAndReusedNativeIdDoNotSkipNextKey() public {
        (uint256 id, bytes32 key, uint256 nativeId) = _request(10e18, 1);
        vm.expectRevert(abi.encodeWithSelector(StreamingClaim4626.ActiveRequest.selector, id));
        terminal.requestExit(1e18, 1e18);
        _assertPending(id, nativeId, key, 10e18, 0);
        _progress(id, nativeId, key, 10e18, 0, true);
        venue.setNextRequestId(nativeId);
        vm.expectRevert(abi.encodeWithSelector(StreamingClaim4626.NativeRequestAlreadyUsed.selector, nativeId));
        terminal.requestExit(1e18, 1e18);
        _assertCounts(1);
        assertEq(venue.requestCalls(), 1);
        assertEq(terminal.activeTicketId(), 0);
        assertEq(terminal.balanceOf(address(this)), 990e18);
        assertEq(venue.balanceOf(address(terminal)), 990e18);
        venue.setNextRequestId(100);
        (, bytes32 nextKey, uint256 nextNativeId) = _request(1e18, 2);
        assertNotEq(nextKey, key);
        assertEq(nextNativeId, 100);
    }

    function test_HostileCallbacksCannotOpenExtraTicketsOrProgress() public {
        venue.setAttemptReentry(true);
        (uint256 id, bytes32 key, uint256 nativeId) = _request(10e18, 1);
        assertTrue(venue.reentryBlocked());
        venue.setClaimStep(4e18);
        _progress(id, nativeId, key, 4e18, 6e18, false);
        assertTrue(venue.reentryBlocked());
        assertEq(terminal.progressIndex(), 1);
        venue.setClaimStep(0);
        _progress(id, nativeId, key, 6e18, 0, true);
        assertTrue(venue.reentryBlocked());
        assertEq(terminal.progressIndex(), 2);
        _request(1e18, 2);
    }

    function test_CounterIdentityDoesNotAuthenticateCounterfeitProvenance() public {
        SCVenue otherVenue = new SCVenue(asset);
        SCRawDeployer raw = new SCRawDeployer();
        StreamingClaim4626 lookalike = StreamingClaim4626(
            raw.deploy(
                keccak256("streaming-claim-test"),
                1,
                address(this),
                address(otherVenue),
                address(asset),
                factory.capabilities(),
                factory.finalityProfileHash()
            )
        );
        IAsyncExitLedger otherLedger = IAsyncExitLedger(lookalike.asyncExitLedger());
        assertFalse(factory.isFactoryTerminal(address(lookalike)));
        assertEq(lookalike.factory(), address(raw));
        assertEq(otherLedger.vault(), address(lookalike));
        assertEq(lookalike.requestEpoch(), otherLedger.ticketCount());
        asset.mint(address(this), 10e18);
        asset.approve(address(lookalike), 10e18);
        lookalike.deposit(10e18, address(this));
        (uint256 id, bytes32 key, uint256 nativeId) = lookalike.requestExit(10e18, 10e18);
        assertEq(lookalike.requestEpoch(), otherLedger.ticketCount());
        assertEq(
            key, keccak256(abi.encode(DOMAIN, block.chainid, address(lookalike), address(otherVenue), nativeId, id))
        );
        otherVenue.setClaimStep(4e18);
        lookalike.progressExit();
        assertEq(lookalike.requestEpoch(), otherLedger.ticketCount());
        assertEq(lookalike.activeExternalKey(), key);
        assertEq(asset.balanceOf(address(this)), 4e18);
        otherVenue.setClaimStep(0);
        lookalike.progressExit();
        assertEq(lookalike.requestEpoch(), otherLedger.ticketCount());
        assertEq(otherLedger.ticket(id).externalKey, key);
        assertEq(asset.balanceOf(address(this)), 10e18);
        assertEq(uint8(otherLedger.ticket(id).state), uint8(IAsyncExitLedger.State.SETTLED));
        assertFalse(factory.isFactoryTerminal(address(lookalike)));
        _assertCounts(0);
    }

    function testFuzz_BoundedPartialCyclesPreserveCountsAndKeys(uint8 rawCycles, uint8 rawParts, uint96 rawStep)
        public
    {
        uint256 cycles = bound(uint256(rawCycles), 1, 6);
        uint256 parts = bound(uint256(rawParts), 2, 8);
        uint256 step = bound(uint256(rawStep), 1, 1e18);
        uint256 amount = parts * step;
        venue.setClaimStep(step);
        for (uint256 cycle = 1; cycle <= cycles; ++cycle) {
            (uint256 id, bytes32 key, uint256 nativeId) = _request(amount, cycle);
            for (uint256 part = 1; part <= parts; ++part) {
                _progress(id, nativeId, key, step, amount - part * step, part == parts);
            }
        }
        assertEq(terminal.progressIndex(), cycles * parts);
    }

    function _request(uint256 amount, uint256 expectedCount)
        internal
        returns (uint256 id, bytes32 key, uint256 nativeId)
    {
        _assertCounts(expectedCount - 1);
        (id, key, nativeId) = terminal.requestExit(amount, amount);
        _assertCounts(expectedCount);
        assertEq(id, expectedCount);
        assertEq(key, _key(nativeId, expectedCount));
        _assertPending(id, nativeId, key, amount, 0);
    }

    function _progress(uint256 id, uint256 nativeId, bytes32 key, uint256 receipt, uint256 remaining, bool done)
        internal
    {
        uint256 beforeBalance = asset.balanceOf(address(this));
        uint256 beforeReceipts = ledger.ticket(id).cumulativeTerminalReceipts;
        uint256 beforeIndex = terminal.progressIndex();
        (uint256 actualId, uint256 actualNativeId, uint256 actualReceipt, bool actualDone) = terminal.progressExit();
        assertEq(actualId, id);
        assertEq(actualNativeId, nativeId);
        assertEq(actualReceipt, receipt);
        assertEq(actualDone, done);
        assertEq(asset.balanceOf(address(this)) - beforeBalance, receipt);
        assertEq(asset.balanceOf(address(terminal)), 0);
        assertEq(terminal.progressIndex(), beforeIndex + 1);
        _assertCounts(id);
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(id);
        assertEq(facts.externalKey, key);
        assertEq(key, _key(nativeId, id));
        assertEq(facts.cumulativeTerminalReceipts, beforeReceipts + receipt);
        assertTrue(ledger.externalKeyUsed(address(venue), key));
        if (done) {
            assertEq(terminal.activeTicketId(), 0);
            assertEq(terminal.activeExternalKey(), bytes32(0));
            assertEq(terminal.activeRequestId(), 0);
            assertEq(terminal.activeRemainingClaim(), 0);
            assertEq(uint8(facts.state), uint8(IAsyncExitLedger.State.SETTLED));
        } else {
            _assertPending(id, nativeId, key, remaining, beforeReceipts + receipt);
        }
        (uint256 actualRemaining, bool actualTerminal) = venue.status(address(terminal), nativeId);
        assertEq(actualRemaining, remaining);
        assertEq(actualTerminal, done);
    }

    function _assertPending(uint256 id, uint256 nativeId, bytes32 key, uint256 remaining, uint256 receipts)
        internal
        view
    {
        _assertCounts(id);
        assertEq(terminal.activeTicketId(), id);
        assertEq(terminal.activeExternalKey(), key);
        assertEq(terminal.activeRequestId(), nativeId);
        assertEq(terminal.activeRemainingClaim(), remaining);
        assertTrue(terminal.nativeRequestUsed(nativeId));
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(id);
        assertEq(facts.externalKey, key);
        assertEq(
            uint8(facts.state),
            uint8(receipts == 0 ? IAsyncExitLedger.State.PENDING : IAsyncExitLedger.State.PARTIALLY_CLAIMED)
        );
        assertEq(facts.cumulativeTerminalReceipts, receipts);
        assertTrue(ledger.externalKeyUsed(address(venue), key));
        (uint256 actualRemaining, bool done) = venue.status(address(terminal), nativeId);
        assertEq(actualRemaining, remaining);
        assertFalse(done);
    }

    function _assertPartialRollback(uint256 id, uint256 nativeId, bytes32 key) internal view {
        _assertPending(id, nativeId, key, 7e18, 3e18);
        assertEq(terminal.progressIndex(), 1);
        assertEq(venue.claimCalls(), 1);
        assertEq(asset.balanceOf(address(this)), 3e18);
        assertEq(asset.balanceOf(address(terminal)), 0);
        assertEq(asset.balanceOf(address(venue)), 997e18);
    }

    function _assertEmptyRequestRollback() internal view {
        _assertCounts(0);
        assertEq(terminal.activeTicketId(), 0);
        assertEq(terminal.activeExternalKey(), bytes32(0));
        assertEq(terminal.activeRequestId(), 0);
        assertEq(terminal.activeRemainingClaim(), 0);
        assertEq(terminal.progressIndex(), 0);
        assertEq(venue.requestCalls(), 0);
        assertEq(venue.nextRequestId(), 1);
        assertFalse(terminal.nativeRequestUsed(1));
        (uint256 remaining, bool forcedTerminal) = venue.requests(address(terminal), 1);
        assertEq(remaining, 0);
        assertFalse(forcedTerminal);
        assertEq(terminal.balanceOf(address(this)), 1000e18);
        assertEq(venue.balanceOf(address(terminal)), 1000e18);
        assertEq(asset.balanceOf(address(this)), 0);
        assertEq(asset.balanceOf(address(terminal)), 0);
        assertEq(asset.balanceOf(address(venue)), 1000e18);
        assertFalse(ledger.externalKeyUsed(address(venue), _key(1, 1)));
    }

    function _assertCounts(uint256 expected) internal view {
        assertEq(terminal.requestEpoch(), expected);
        assertEq(ledger.ticketCount(), expected);
        assertEq(terminal.requestEpoch(), ledger.ticketCount());
    }

    function _key(uint256 nativeId, uint256 epoch) internal view returns (bytes32) {
        return keccak256(abi.encode(DOMAIN, block.chainid, address(terminal), address(venue), nativeId, epoch));
    }
}
