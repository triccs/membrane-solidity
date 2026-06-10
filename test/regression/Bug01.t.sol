// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Governance} from "../../contracts/Governance.sol";

/// @title  Bug01_ExpeditedExtensionTimeOrdering
/// @notice Regression for the time-ordering bug in
///         `set_status_and_extend` (Quint `organs/governance.qnt:274-295`):
///         the Rust port updated `end_time` only when an expedited proposal
///         missed quorum and was extended to the normal voting period,
///         leaving `delayed_end_time` and `expiration_time` at their
///         original (now too-low) values. After extension this would let
///         `end_time > delayed_end_time` slip past the
///         `inv_time_ordering` invariant
///         `start_time <= end_time <= delayed_end_time <= expiration_time`.
///
///         The Solidity port fixes the bug: `endProposal` recomputes ALL
///         THREE downstream timestamps (`end`, `delayed_end`, `expiration`)
///         in lockstep when an expedited proposal extends. This test must
///         remain green forever — see
///         `/Users/EBmic/.claude/projects/-Users-EBmic/memory/MEMORY.md`
///         and the master plan's Phase C row.
contract Bug01_ExpeditedExtensionTimeOrdering is Test {
    Governance internal gov;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOVERNANCE = address(0xB0B);
    address internal constant ALICE = address(0xA1);

    uint64 internal constant VOTING_PERIOD = 5 days;
    uint64 internal constant EXP_VOTING_PERIOD = 1 days;
    uint64 internal constant DELAY = 1 days;
    uint64 internal constant EXPIRATION = 7 days;

    function setUp() public {
        Governance.Config memory cfg = Governance.Config({
            minimum_total_stake: 1_000_000_000_000,
            vesting_voting_power_multiplier: 2e17,
            proposal_voting_period: VOTING_PERIOD,
            expedited_proposal_voting_period: EXP_VOTING_PERIOD,
            proposal_effective_delay: DELAY,
            proposal_expiration_period: EXPIRATION,
            proposal_required_stake: 2_000_000_000,
            proposal_required_quorum: 33e16,
            proposal_required_threshold: 51e16,
            quadratic_voting: false
        });
        gov = new Governance(OWNER, GOVERNANCE, cfg);
        vm.warp(1_700_000_000);
    }

    /// @notice Forward witness — submit an expedited proposal, miss quorum,
    ///         extend to normal voting period, then assert all three
    ///         downstream timestamps moved together so that
    ///         `start <= end <= delayed_end <= expiration` continues to
    ///         hold (the post-fix `inv_time_ordering`).
    function test_ExtendedProposal_TimeOrderingPreserved() public {
        Governance.ProposalMessage[] memory msgs = new Governance.ProposalMessage[](0);
        vm.prank(ALICE);
        uint256 pid =
            gov.submitProposal(
                Governance.SubmitInput({
                    title: "Urgent",
                    description: "Quick",
                    link: "",
                    messages: msgs,
                    submitter_voting_power: 10_000_000_000,
                    total_system_stake: 5_000_000_000_000_000,
                    expedited: true
                })
            );

        // Pre-extension snapshot.
        (uint64 startBefore, uint64 endBefore, uint64 delayedBefore, uint64 expirationBefore) =
            gov.getProposalTimes(pid);
        assertLe(startBefore, endBefore);
        assertLe(endBefore, delayedBefore);
        assertLe(delayedBefore, expirationBefore);

        // Wait past the expedited end_time without quorum.
        vm.warp(block.timestamp + EXP_VOTING_PERIOD + 1);
        gov.endProposal(pid, 1e30); // huge total → quorum miss guaranteed

        // Post-extension snapshot.
        (uint64 startAfter, uint64 endAfter, uint64 delayedAfter, uint64 expirationAfter) =
            gov.getProposalTimes(pid);

        // PORT-FIX: end, delayed, expiration must ALL advance.
        // The Rust bug would only have moved `endAfter`.
        assertGt(endAfter, endBefore, "end_time must advance");
        assertGt(delayedAfter, delayedBefore, "delayed_end_time must advance - Bug #1 fix");
        assertGt(expirationAfter, expirationBefore, "expiration_time must advance - Bug #1 fix");

        // Time-ordering invariant must continue to hold post-extension.
        assertLe(startAfter, endAfter);
        assertLe(endAfter, delayedAfter);
        assertLe(delayedAfter, expirationAfter);

        // The Rust-bug shape would leave delayedAfter == delayedBefore and
        // expirationAfter == expirationBefore; with `endAfter > endBefore`
        // this is exactly the predicate `endAfter > delayedAfter`. Assert
        // its NEGATION as the canonical regression check.
        assertFalse(endAfter > delayedAfter, "Bug #1: end_time would have overshot delayed_end_time");
        assertFalse(delayedAfter > expirationAfter, "Bug #1: delayed_end_time would have overshot expiration_time");

        // The new windows are in lockstep with the freshly stamped end_time.
        assertEq(delayedAfter, endAfter + DELAY);
        assertEq(expirationAfter, delayedAfter + EXPIRATION);

        // Status remains Active per the spec; expedited_extended is set.
        Governance.Proposal memory p = gov.getActiveProposal(pid);
        assertEq(uint8(p.status), uint8(Governance.ProposalStatus.Active));
        assertTrue(p.expedited_extended);
    }

    /// @notice Once-only extension — second `endProposal` must finalize,
    ///         not extend a second time. Belt-and-braces against a future
    ///         re-introduction of the bug as an unbounded re-extension.
    function test_ExtendedOnce_Only() public {
        Governance.ProposalMessage[] memory msgs = new Governance.ProposalMessage[](0);
        vm.prank(ALICE);
        uint256 pid =
            gov.submitProposal(
                Governance.SubmitInput({
                    title: "Urgent",
                    description: "Quick",
                    link: "",
                    messages: msgs,
                    submitter_voting_power: 10_000_000_000,
                    total_system_stake: 5_000_000_000_000_000,
                    expedited: true
                })
            );

        vm.warp(block.timestamp + EXP_VOTING_PERIOD + 1);
        gov.endProposal(pid, 1e30);

        (, uint64 endAfter1, uint64 delayedAfter1, uint64 expAfter1) = gov.getProposalTimes(pid);

        // Second call past the new end_time — must finalize as Rejected.
        vm.warp(uint256(endAfter1) + 1);
        gov.endProposal(pid, 1e30);

        (, uint64 endAfter2, uint64 delayedAfter2, uint64 expAfter2) = gov.getProposalTimes(pid);
        // No re-extension.
        assertEq(endAfter2, endAfter1);
        assertEq(delayedAfter2, delayedAfter1);
        assertEq(expAfter2, expAfter1);
        assertEq(uint8(gov.getProposalStatus(pid)), uint8(Governance.ProposalStatus.Rejected));
    }
}
