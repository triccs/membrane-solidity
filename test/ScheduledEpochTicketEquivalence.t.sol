// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {SOSToken, SOSVenue, SOSRawDeployer} from "./ScheduledOneShot4626Family.t.sol";
import {IAsyncExitLedger} from "../contracts/interfaces/IAsyncExitLedger.sol";
import {AsyncExitLedger} from "../contracts/vaults/AsyncExitLedger.sol";
import {ScheduledOneShot4626} from "../contracts/vaults/ScheduledOneShot4626.sol";
import {ScheduledOneShot4626Factory} from "../contracts/vaults/ScheduledOneShot4626Factory.sol";

/// @notice Characterizes the existing epoch mirror; does not retire it.
/// @dev Real family factory, terminal and ledger, existing family venue fixture.
///      L4 characterization only: no live-venue conformance or all-family claim.
contract ScheduledEpochTicketEquivalenceTest is Test {
    bytes32 internal constant DOMAIN = keccak256("membrane.scheduled-one-shot.external-key.v1");
    SOSToken internal asset;
    SOSVenue internal venue;
    ScheduledOneShot4626Factory internal factory;
    ScheduledOneShot4626 internal terminal;
    IAsyncExitLedger internal ledger;

    function setUp() public {
        asset = new SOSToken();
        venue = new SOSVenue(asset);
        factory = new ScheduledOneShot4626Factory(keccak256("scheduled-one-shot-test"), 1);
        terminal = ScheduledOneShot4626(factory.createTerminal(address(this), address(venue), address(asset)));
        ledger = IAsyncExitLedger(terminal.asyncExitLedger());
        asset.mint(address(this), 1000e18);
        asset.approve(address(terminal), type(uint256).max);
        terminal.deposit(1000e18, address(this));
        _assertCounts(0);
        assertEq(ledger.vault(), address(terminal));
        assertTrue(factory.isFactoryTerminal(address(terminal)));
    }

    /// @dev Negative-control viability witness: intentionally independent of the
    ///      mirror and key formula, so the +2 epoch mutant can still execute.
    function test_OrdinaryLifecycleViabilityWithoutMirrorAssertion() public {
        (uint256 id, bytes32 key) = terminal.requestExit(10e18, 10e18);
        assertEq(id, 1);
        assertTrue(key != bytes32(0));
        vm.warp(venue.unlock(address(terminal)));
        (uint256 settledId, uint256 receipt) = terminal.finalizeExit();
        assertEq(settledId, id);
        assertEq(receipt, 10e18);
        assertEq(asset.balanceOf(address(this)), 10e18);
        assertEq(asset.balanceOf(address(terminal)), 0);
        assertEq(uint8(ledger.ticket(id).state), uint8(IAsyncExitLedger.State.SETTLED));
    }

    /// @dev The counter identity also holds in a directly constructed lookalike;
    ///      it is characterization evidence, never factory provenance authority.
    function test_CounterfeitIdentityDoesNotAuthenticateFactoryProvenance() public {
        SOSVenue otherVenue = new SOSVenue(asset);
        SOSRawDeployer raw = new SOSRawDeployer();
        ScheduledOneShot4626 lookalike = ScheduledOneShot4626(
            raw.deploy(
                keccak256("scheduled-one-shot-test"),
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
        (uint256 id, bytes32 key) = lookalike.requestExit(10e18, 10e18);
        assertEq(lookalike.requestEpoch(), otherLedger.ticketCount());
        assertEq(id, 1);
        assertEq(key, otherLedger.ticket(id).externalKey);
        vm.warp(otherVenue.unlock(address(lookalike)));
        lookalike.finalizeExit();
        assertEq(lookalike.requestEpoch(), otherLedger.ticketCount());
        assertEq(uint8(otherLedger.ticket(id).state), uint8(IAsyncExitLedger.State.SETTLED));
        assertEq(asset.balanceOf(address(this)), 10e18);
        assertFalse(factory.isFactoryTerminal(address(lookalike)));
        _assertCounts(0);
    }

    function test_RepeatedDelayedCompletionPreservesOldKeys() public {
        bytes32 firstKey;
        for (uint256 i = 1; i <= 4; ++i) {
            (, bytes32 key) = _request(10e18, i);
            if (i == 1) firstKey = key;
            if (i > 1) assertNotEq(key, firstKey);
            vm.warp(venue.unlock(address(terminal)) + 37 days);
            _complete(i, 10e18);
            assertEq(ledger.ticket(1).externalKey, firstKey);
            assertTrue(ledger.externalKeyUsed(address(venue), firstKey));
        }
    }

    function test_RequestFailureRollsBackVenueAndCountersBeforeRetry() public {
        venue.setRequestFaults(true, false);
        vm.expectRevert();
        terminal.requestExit(10e18, 10e18);
        _assertEmptyRequestRollback();
        venue.setRequestFaults(false, true);
        vm.expectRevert(abi.encodeWithSelector(ScheduledOneShot4626.NativeRequestMismatch.selector, 10e18 + 1, 10e18));
        terminal.requestExit(10e18, 10e18);
        _assertEmptyRequestRollback();
        venue.setRequestFaults(false, false);
        _request(10e18, 1);
    }

    function test_LedgerOpenFailureRollsBackAlreadyIncrementedEpoch() public {
        uint256 originalTime = vm.getBlockTimestamp();
        uint256 overflowTime = uint256(type(uint64).max) + 1;
        vm.warp(overflowTime);
        vm.expectRevert(abi.encodeWithSelector(AsyncExitLedger.TimestampOverflow.selector, overflowTime));
        terminal.requestExit(10e18, 10e18);
        _assertEmptyRequestRollback();
        vm.warp(originalTime);
        _request(10e18, 1);
    }

    function test_FailedFinalizationsKeepSameTicketAndKeyUntilRetry() public {
        (, bytes32 key) = _request(10e18, 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                ScheduledOneShot4626.RequestNotMature.selector, venue.unlock(address(terminal)), block.timestamp
            )
        );
        terminal.finalizeExit();
        _assertPending(1, key, 10e18);
        vm.warp(venue.unlock(address(terminal)));
        // All three fail after entering the claim boundary; partial/nonvoid
        // failures must restore native pending rights and token transfers too.
        for (uint8 fault = 1; fault <= 3; ++fault) {
            venue.setClaimFault(fault);
            vm.expectRevert();
            terminal.finalizeExit();
            _assertPending(1, key, 10e18);
            assertEq(asset.balanceOf(address(this)), 0);
            assertEq(asset.balanceOf(address(terminal)), 0);
        }
        venue.setClaimFault(0);
        asset.setTaxed(true);
        vm.expectRevert();
        terminal.finalizeExit();
        _assertPending(1, key, 10e18);
        asset.setTaxed(false);
        _complete(1, 10e18);
        _request(7e18, 2);
    }

    function test_HostileCallbacksCannotCreateExtraTickets() public {
        venue.setAttemptReentry(true);
        (, bytes32 key) = _request(10e18, 1);
        assertTrue(venue.reentryBlocked());
        _assertPending(1, key, 10e18);
        vm.warp(venue.unlock(address(terminal)));
        _complete(1, 10e18);
        assertTrue(venue.reentryBlocked());
        _request(5e18, 2);
        assertTrue(venue.reentryBlocked());
    }

    function test_ActiveRequestRejectionDoesNotSkipNextExternalKey() public {
        (, bytes32 key) = _request(10e18, 1);
        vm.expectRevert(abi.encodeWithSelector(ScheduledOneShot4626.ActiveRequest.selector, 1));
        terminal.requestExit(1e18, 1e18);
        _assertPending(1, key, 10e18);
        vm.warp(venue.unlock(address(terminal)));
        _complete(1, 10e18);
        _request(8e18, 2);
    }

    function testFuzz_BoundedLifecycleCountsAndKeys(uint8 rawCycles, uint96 rawAmount, uint32 rawDelay) public {
        uint256 cycles = bound(uint256(rawCycles), 1, 12);
        uint256 amount = bound(uint256(rawAmount), 1, 10e18);
        uint256 delay = bound(uint256(rawDelay), 0, 90 days);
        for (uint256 i = 1; i <= cycles; ++i) {
            (, bytes32 key) = _request(amount, i);
            vm.expectRevert(
                abi.encodeWithSelector(
                    ScheduledOneShot4626.RequestNotMature.selector, venue.unlock(address(terminal)), block.timestamp
                )
            );
            terminal.finalizeExit();
            _assertPending(i, key, amount);
            vm.warp(venue.unlock(address(terminal)) + delay);
            _complete(i, amount);
        }
    }

    function _request(uint256 amount, uint256 expectedCount) internal returns (uint256 id, bytes32 key) {
        (id, key) = terminal.requestExit(amount, amount);
        _assertCounts(expectedCount);
        assertEq(id, expectedCount);
        // The candidate key must be byte-for-byte identical with the original
        // epoch key when substituting the ledger's prospective/actual count.
        assertEq(key, _key(expectedCount));
        _assertPending(id, key, amount);
    }

    function _complete(uint256 expectedCount, uint256 amount) internal {
        uint256 beforeBalance = asset.balanceOf(address(this));
        (uint256 id, uint256 receipt) = terminal.finalizeExit();
        assertEq(id, expectedCount);
        assertEq(receipt, amount);
        assertEq(asset.balanceOf(address(this)) - beforeBalance, amount);
        assertEq(asset.balanceOf(address(terminal)), 0);
        _assertCounts(expectedCount);
        assertEq(terminal.activeTicketId(), 0);
        assertEq(terminal.activeExternalKey(), bytes32(0));
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(id);
        assertEq(uint8(facts.state), uint8(IAsyncExitLedger.State.SETTLED));
        assertEq(facts.externalKey, _key(id));
        assertEq(facts.cumulativeTerminalReceipts, amount);
        assertTrue(ledger.externalKeyUsed(address(venue), facts.externalKey));
    }

    function _assertPending(uint256 id, bytes32 key, uint256 amount) internal view {
        _assertCounts(id);
        assertEq(terminal.activeTicketId(), id);
        assertEq(terminal.activeExternalKey(), key);
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(id);
        assertEq(facts.externalKey, key);
        assertEq(uint8(facts.state), uint8(IAsyncExitLedger.State.PENDING));
        assertEq(facts.cumulativeTerminalReceipts, 0);
        assertTrue(ledger.externalKeyUsed(address(venue), key));
        assertEq(venue.pending(address(terminal)), amount);
    }

    function _assertEmptyRequestRollback() internal view {
        _assertCounts(0);
        assertEq(terminal.activeTicketId(), 0);
        assertEq(terminal.activeExternalKey(), bytes32(0));
        assertEq(venue.requestCalls(), 0);
        assertEq(venue.unlock(address(terminal)), 0);
        assertEq(venue.pending(address(terminal)), 0);
        assertEq(venue.balanceOf(address(terminal)), 1000e18);
        assertEq(terminal.totalSupply(), 1000e18);
        assertFalse(ledger.externalKeyUsed(address(venue), _key(1)));
    }

    function _assertCounts(uint256 expected) internal view {
        assertEq(terminal.requestEpoch(), ledger.ticketCount(), "epoch/ticket mirror diverged");
        assertEq(ledger.ticketCount(), expected);
    }

    function _key(uint256 count) internal view returns (bytes32) {
        return keccak256(abi.encode(DOMAIN, block.chainid, address(terminal), address(venue), count));
    }
}
