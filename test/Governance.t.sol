// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Governance, IStakingVotingPower} from "../contracts/Governance.sol";
import {MembraneAccessControl} from "../contracts/lib/AccessControl.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {MembraneMath} from "../contracts/lib/Math.sol";

/// @notice Trivial sink that records the last-decoded uint passed via
///         a proposal-execution call. Used as a `messages[i].target`.
contract TargetSink {
    uint256 public lastValue;
    bool public alwaysFail;

    function setValue(uint256 v) external {
        lastValue = v;
    }

    function setFail(bool f) external {
        alwaysFail = f;
    }

    function maybeRevert() external view {
        require(!alwaysFail, "sink: forced revert");
    }
}

contract GovernanceTest is Test {
    Governance internal gov;
    TargetSink internal sink;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOVERNANCE = address(0xB0B);
    address internal constant ALICE = address(0xA1);
    address internal constant BOB = address(0xB1);
    address internal constant CAROL = address(0xCC);
    address internal constant DAVE = address(0xDD);

    uint64 internal constant VOTING_PERIOD = 5 days;
    uint64 internal constant EXP_VOTING_PERIOD = 1 days;
    uint64 internal constant DELAY = 1 days;
    uint64 internal constant EXPIRATION = 7 days;

    function _baseCfg() internal pure returns (Governance.Config memory c) {
        c = Governance.Config({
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
    }

    function setUp() public {
        gov = new Governance(OWNER, GOVERNANCE, _baseCfg());
        sink = new TargetSink();
        // Phase O Stream 3.A — initialize the cross-organ wiring once.
        // The staking contract is wired with a dummy address (most tests
        // don't exercise voting-power reads; tests that DO override via
        // a sub-instance).
        vm.prank(OWNER);
        gov.initialize(address(0xBEEF));
        // Skip past the genesis timestamp so end_time arithmetic is sane.
        vm.warp(1_700_000_000);
    }

    // ---------------------------------------------------------------
    // Constructor / config validation
    // ---------------------------------------------------------------

    function test_Constructor_RejectsLowQuorum() public {
        Governance.Config memory bad = _baseCfg();
        bad.proposal_required_quorum = 1;
        vm.expectRevert(Governance.ConfigOutOfBounds.selector);
        new Governance(OWNER, GOVERNANCE, bad);
    }

    function test_Constructor_RejectsHighQuorum() public {
        Governance.Config memory bad = _baseCfg();
        bad.proposal_required_quorum = 2e18;
        vm.expectRevert(Governance.ConfigOutOfBounds.selector);
        new Governance(OWNER, GOVERNANCE, bad);
    }

    function test_Constructor_RejectsLowThreshold() public {
        Governance.Config memory bad = _baseCfg();
        bad.proposal_required_threshold = 1;
        vm.expectRevert(Governance.ConfigOutOfBounds.selector);
        new Governance(OWNER, GOVERNANCE, bad);
    }

    function test_Constructor_RejectsHighThreshold() public {
        Governance.Config memory bad = _baseCfg();
        bad.proposal_required_threshold = 2e18;
        vm.expectRevert(Governance.ConfigOutOfBounds.selector);
        new Governance(OWNER, GOVERNANCE, bad);
    }

    function test_Constructor_RejectsTooShortVotingPeriod() public {
        Governance.Config memory bad = _baseCfg();
        bad.proposal_voting_period = 1 hours;
        vm.expectRevert(Governance.ConfigOutOfBounds.selector);
        new Governance(OWNER, GOVERNANCE, bad);
    }

    function test_Constructor_RejectsTooLongVotingPeriod() public {
        Governance.Config memory bad = _baseCfg();
        bad.proposal_voting_period = 30 days;
        vm.expectRevert(Governance.ConfigOutOfBounds.selector);
        new Governance(OWNER, GOVERNANCE, bad);
    }

    function test_Constructor_RejectsTooShortExpedited() public {
        Governance.Config memory bad = _baseCfg();
        bad.expedited_proposal_voting_period = 1 hours;
        vm.expectRevert(Governance.ConfigOutOfBounds.selector);
        new Governance(OWNER, GOVERNANCE, bad);
    }

    function test_Constructor_RejectsTooLongExpedited() public {
        Governance.Config memory bad = _baseCfg();
        bad.expedited_proposal_voting_period = 30 days;
        vm.expectRevert(Governance.ConfigOutOfBounds.selector);
        new Governance(OWNER, GOVERNANCE, bad);
    }

    function test_Constructor_RejectsTooLongDelay() public {
        Governance.Config memory bad = _baseCfg();
        bad.proposal_effective_delay = 7 days;
        vm.expectRevert(Governance.ConfigOutOfBounds.selector);
        new Governance(OWNER, GOVERNANCE, bad);
    }

    function test_Constructor_RejectsTooShortExpiration() public {
        Governance.Config memory bad = _baseCfg();
        bad.proposal_expiration_period = 1 hours;
        vm.expectRevert(Governance.ConfigOutOfBounds.selector);
        new Governance(OWNER, GOVERNANCE, bad);
    }

    function test_Constructor_RejectsTooLongExpiration() public {
        Governance.Config memory bad = _baseCfg();
        bad.proposal_expiration_period = 30 days;
        vm.expectRevert(Governance.ConfigOutOfBounds.selector);
        new Governance(OWNER, GOVERNANCE, bad);
    }

    function test_Constructor_RejectsLowRequiredStake() public {
        Governance.Config memory bad = _baseCfg();
        bad.proposal_required_stake = 1;
        vm.expectRevert(Governance.ConfigOutOfBounds.selector);
        new Governance(OWNER, GOVERNANCE, bad);
    }

    function test_Constructor_RejectsHighRequiredStake() public {
        Governance.Config memory bad = _baseCfg();
        bad.proposal_required_stake = 6_000_000_000;
        vm.expectRevert(Governance.ConfigOutOfBounds.selector);
        new Governance(OWNER, GOVERNANCE, bad);
    }

    // ---------------------------------------------------------------
    // SubmitProposal
    // ---------------------------------------------------------------

    function _emptyMessages() internal pure returns (Governance.ProposalMessage[] memory m) {
        m = new Governance.ProposalMessage[](0);
    }

    function _mkInput(
        string memory title,
        string memory description,
        Governance.ProposalMessage[] memory messages,
        uint256 power,
        uint256 totalStake,
        bool expedited
    ) internal pure returns (Governance.SubmitInput memory) {
        return Governance.SubmitInput({
            title: title,
            description: description,
            link: "",
            messages: messages,
            submitter_voting_power: power,
            total_system_stake: totalStake,
            expedited: expedited
        });
    }

    function test_Submit_StartsActive_WhenAboveStakeThreshold() public {
        vm.prank(ALICE);
        uint256 pid = gov.submitProposal(
            _mkInput("T", "D", _emptyMessages(), 10_000_000_000, 5_000_000_000_000_000, false)
        );
        assertEq(pid, 1);
        assertTrue(gov.isActive(1));
        assertFalse(gov.isPending(1));
        assertEq(uint8(gov.getProposalStatus(1)), uint8(Governance.ProposalStatus.Active));
    }

    function test_Submit_StartsPending_WhenBelowStakeThreshold() public {
        vm.prank(ALICE);
        gov.submitProposal(_mkInput("T", "D", _emptyMessages(), 500_000_000, 5_000_000_000_000_000, false));
        assertFalse(gov.isActive(1));
        assertTrue(gov.isPending(1));
        assertEq(uint8(gov.getProposalStatus(1)), uint8(Governance.ProposalStatus.Pending));
    }

    function test_Submit_RejectsBelowMinimumTotalStake() public {
        vm.prank(ALICE);
        vm.expectRevert(
            abi.encodeWithSelector(
                Governance.InsufficientTotalStake.selector, uint256(1), uint256(1_000_000_000_000)
            )
        );
        gov.submitProposal(_mkInput("T", "D", _emptyMessages(), 100, 1, false));
    }

    function test_Submit_RejectsZeroVotingPower() public {
        vm.prank(ALICE);
        vm.expectRevert(Governance.ZeroVotingPower.selector);
        gov.submitProposal(_mkInput("T", "D", _emptyMessages(), 0, 5_000_000_000_000_000, false));
    }

    function test_Submit_StoresExpedited() public {
        vm.prank(ALICE);
        gov.submitProposal(_mkInput("T", "D", _emptyMessages(), 10_000_000_000, 5_000_000_000_000_000, true));
        Governance.Proposal memory p = gov.getActiveProposal(1);
        assertTrue(p.expedited);
        assertEq(p.end_time, uint64(block.timestamp) + EXP_VOTING_PERIOD);
    }

    function test_Submit_TimeOrderingHolds() public {
        vm.prank(ALICE);
        gov.submitProposal(_mkInput("T", "D", _emptyMessages(), 10_000_000_000, 5_000_000_000_000_000, false));
        (uint64 s, uint64 e, uint64 de, uint64 ex) = gov.getProposalTimes(1);
        assertLe(s, e);
        assertLe(e, de);
        assertLe(de, ex);
    }

    function test_Submit_StoresMessages() public {
        Governance.ProposalMessage[] memory msgs = new Governance.ProposalMessage[](2);
        msgs[0] = Governance.ProposalMessage({
            target: address(sink),
            data: abi.encodeWithSelector(TargetSink.setValue.selector, uint256(7))
        });
        msgs[1] =
            Governance.ProposalMessage({target: address(sink), data: abi.encodeWithSelector(TargetSink.setFail.selector, false)});
        vm.prank(ALICE);
        gov.submitProposal(_mkInput("T", "D", msgs, 10_000_000_000, 5_000_000_000_000_000, false));
        assertEq(gov.getMessageCount(1), 2);
    }

    // ---------------------------------------------------------------
    // CastVote
    // ---------------------------------------------------------------

    function _seedActive(address submitter, uint256 power) internal returns (uint256 pid) {
        vm.prank(submitter);
        pid = gov.submitProposal(_mkInput("T", "D", _emptyMessages(), power, 5_000_000_000_000_000, false));
    }

    function _seedPending(address submitter, uint256 power) internal returns (uint256 pid) {
        vm.prank(submitter);
        pid = gov.submitProposal(_mkInput("T", "D", _emptyMessages(), power, 5_000_000_000_000_000, false));
    }

    function _seedExpedited(address submitter, uint256 power) internal returns (uint256 pid) {
        vm.prank(submitter);
        pid = gov.submitProposal(_mkInput("T", "D", _emptyMessages(), power, 5_000_000_000_000_000, true));
    }

    function test_Cast_For_RecordsPower() public {
        uint256 pid = _seedActive(ALICE, 10_000_000_000);
        vm.prank(BOB);
        gov.castVote(pid, Governance.VoteOption.For, 4_000_000_000);
        (, uint256 forP,,,) = gov.getProposalPowers(pid);
        assertEq(forP, 4_000_000_000);
        assertTrue(gov.hasVoted(pid, BOB));
    }

    function test_Cast_Against_RecordsPower() public {
        uint256 pid = _seedActive(ALICE, 10_000_000_000);
        vm.prank(BOB);
        gov.castVote(pid, Governance.VoteOption.Against, 1_500_000_000);
        (,, uint256 against,,) = gov.getProposalPowers(pid);
        assertEq(against, 1_500_000_000);
    }

    function test_Cast_Amend_RecordsPower() public {
        uint256 pid = _seedActive(ALICE, 10_000_000_000);
        vm.prank(BOB);
        gov.castVote(pid, Governance.VoteOption.Amend, 1_000_000_000);
        (,,, uint256 amend,) = gov.getProposalPowers(pid);
        assertEq(amend, 1_000_000_000);
    }

    function test_Cast_Remove_RecordsPower() public {
        uint256 pid = _seedActive(ALICE, 10_000_000_000);
        vm.prank(BOB);
        gov.castVote(pid, Governance.VoteOption.Remove, 1_000_000_000);
        (,,,, uint256 rem) = gov.getProposalPowers(pid);
        assertEq(rem, 1_000_000_000);
    }

    function test_Cast_Align_RecordsPower() public {
        uint256 pid = _seedActive(ALICE, 10_000_000_000);
        vm.prank(BOB);
        gov.castVote(pid, Governance.VoteOption.Align, 1_000);
        (uint256 aligned,,,,) = gov.getProposalPowers(pid);
        assertEq(aligned, 10_000_000_000 + 1_000);
    }

    function test_Cast_RejectsZeroPower() public {
        uint256 pid = _seedActive(ALICE, 10_000_000_000);
        vm.prank(BOB);
        vm.expectRevert(Governance.ZeroVotingPower.selector);
        gov.castVote(pid, Governance.VoteOption.For, 0);
    }

    function test_Cast_RejectsUnknownProposal() public {
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(Governance.ProposalNotFound.selector, uint256(99)));
        gov.castVote(99, Governance.VoteOption.For, 1);
    }

    function test_Cast_RejectsSubmitter() public {
        uint256 pid = _seedActive(ALICE, 10_000_000_000);
        vm.prank(ALICE);
        vm.expectRevert(Governance.SubmitterCannotVote.selector);
        gov.castVote(pid, Governance.VoteOption.For, 1);
    }

    function test_Cast_RejectsDoubleVote() public {
        uint256 pid = _seedActive(ALICE, 10_000_000_000);
        vm.prank(BOB);
        gov.castVote(pid, Governance.VoteOption.For, 1_000);
        vm.prank(BOB);
        vm.expectRevert(Governance.AlreadyVoted.selector);
        gov.castVote(pid, Governance.VoteOption.For, 1_000);
    }

    function test_Cast_RejectsAfterEnd() public {
        uint256 pid = _seedActive(ALICE, 10_000_000_000);
        vm.warp(block.timestamp + VOTING_PERIOD + 1);
        vm.prank(BOB);
        vm.expectRevert(Governance.VotingClosed.selector);
        gov.castVote(pid, Governance.VoteOption.For, 1);
    }

    function test_Cast_PendingRejectsNonAlign() public {
        uint256 pid = _seedPending(ALICE, 500_000_000); // below threshold → pending
        vm.prank(BOB);
        vm.expectRevert(Governance.AlignOnlyForPending.selector);
        gov.castVote(pid, Governance.VoteOption.For, 100);
    }

    function test_Cast_AlignPromotesPendingToActiveAtomically() public {
        uint256 pid = _seedPending(ALICE, 500_000_000);
        assertTrue(gov.isPending(pid));
        // Push aligned_power to threshold (2_000_000_000): need >= 1_500_000_000 more.
        vm.prank(BOB);
        gov.castVote(pid, Governance.VoteOption.Align, 1_500_000_000);
        assertFalse(gov.isPending(pid));
        assertTrue(gov.isActive(pid));
        assertEq(uint8(gov.getProposalStatus(pid)), uint8(Governance.ProposalStatus.Active));
    }

    function test_Cast_AlignBelowThresholdStaysPending() public {
        uint256 pid = _seedPending(ALICE, 500_000_000);
        vm.prank(BOB);
        gov.castVote(pid, Governance.VoteOption.Align, 100);
        assertTrue(gov.isPending(pid));
    }

    // ---------------------------------------------------------------
    // EndProposal — happy path / quorum failure
    // ---------------------------------------------------------------

    function test_End_PassesAtThreshold() public {
        uint256 pid = _seedActive(ALICE, 10_000_000_000_000);
        // Need quorum: aligned + for ≥ 33% of total.
        vm.prank(BOB);
        gov.castVote(pid, Governance.VoteOption.For, 50_000_000_000_000); // dominant For
        vm.warp(block.timestamp + VOTING_PERIOD + 1);
        gov.endProposal(pid, 100_000_000_000_000);
        assertEq(uint8(gov.getProposalStatus(pid)), uint8(Governance.ProposalStatus.Passed));
    }

    function test_End_RejectsBelowQuorum() public {
        uint256 pid = _seedActive(ALICE, 10_000_000_000);
        vm.prank(BOB);
        gov.castVote(pid, Governance.VoteOption.For, 1_000);
        vm.warp(block.timestamp + VOTING_PERIOD + 1);
        gov.endProposal(pid, 1e30);
        assertEq(uint8(gov.getProposalStatus(pid)), uint8(Governance.ProposalStatus.Rejected));
    }

    function test_End_AmendmentDesired() public {
        uint256 pid = _seedActive(ALICE, 10_000_000_000_000);
        // For < 51% but For + Amend >= 51%.
        vm.prank(BOB);
        gov.castVote(pid, Governance.VoteOption.For, 30_000_000_000_000);
        vm.prank(CAROL);
        gov.castVote(pid, Governance.VoteOption.Amend, 70_000_000_000_000);
        vm.warp(block.timestamp + VOTING_PERIOD + 1);
        gov.endProposal(pid, 100_000_000_000_000);
        assertEq(uint8(gov.getProposalStatus(pid)), uint8(Governance.ProposalStatus.AmendmentDesired));
    }

    function test_End_RemovalAtThresholdRejects() public {
        uint256 pid = _seedActive(ALICE, 10_000_000_000_000);
        vm.prank(BOB);
        gov.castVote(pid, Governance.VoteOption.Remove, 100_000_000_000_000);
        vm.warp(block.timestamp + VOTING_PERIOD + 1);
        gov.endProposal(pid, 100_000_000_000_000);
        assertEq(uint8(gov.getProposalStatus(pid)), uint8(Governance.ProposalStatus.Rejected));
    }

    function test_End_QuorumViaAlignedOnlyRejects() public {
        // tv == 0 path: only the submitter's aligned power; quorum may pass
        // but no decisive vote → Rejected.
        uint256 pid = _seedActive(ALICE, 100_000_000_000_000);
        vm.warp(block.timestamp + VOTING_PERIOD + 1);
        gov.endProposal(pid, 100_000_000_000_000);
        assertEq(uint8(gov.getProposalStatus(pid)), uint8(Governance.ProposalStatus.Rejected));
    }

    function test_End_RejectsUnknown() public {
        vm.expectRevert(abi.encodeWithSelector(Governance.ProposalNotFound.selector, uint256(7)));
        gov.endProposal(7, 1);
    }

    function test_End_RejectsBeforeEnd() public {
        uint256 pid = _seedActive(ALICE, 10_000_000_000);
        vm.expectRevert(Governance.VotingNotEnded.selector);
        gov.endProposal(pid, 100);
    }

    function test_End_RejectsTwice() public {
        uint256 pid = _seedActive(ALICE, 10_000_000_000_000);
        vm.prank(BOB);
        gov.castVote(pid, Governance.VoteOption.For, 80_000_000_000_000);
        vm.warp(block.timestamp + VOTING_PERIOD + 1);
        gov.endProposal(pid, 100_000_000_000_000);
        vm.expectRevert(Governance.ProposalNotActiveOrPending.selector);
        gov.endProposal(pid, 100_000_000_000_000);
    }

    // ---------------------------------------------------------------
    // Expedited extension — Bug #1
    // ---------------------------------------------------------------

    function test_End_ExpeditedExtension_UpdatesAllThreeTimes() public {
        uint256 pid = _seedExpedited(ALICE, 10_000_000_000);
        // Capture pre-extension delayed_end / expiration so we can assert
        // BOTH update (Bug #1).
        (, uint64 endBefore, uint64 delayedBefore, uint64 expirationBefore) = gov.getProposalTimes(pid);

        // Wait past end_time without quorum.
        vm.warp(block.timestamp + EXP_VOTING_PERIOD + 1);
        gov.endProposal(pid, 1e30); // huge total → quorum impossible

        (, uint64 endAfter, uint64 delayedAfter, uint64 expirationAfter) = gov.getProposalTimes(pid);

        // All three must move forward.
        assertGt(endAfter, endBefore);
        assertGt(delayedAfter, delayedBefore);
        assertGt(expirationAfter, expirationBefore);

        // Time-ordering invariant must continue to hold.
        assertEq(delayedAfter, endAfter + DELAY);
        assertEq(expirationAfter, delayedAfter + EXPIRATION);

        // Status remains Active.
        assertEq(uint8(gov.getProposalStatus(pid)), uint8(Governance.ProposalStatus.Active));

        Governance.Proposal memory p = gov.getActiveProposal(pid);
        assertTrue(p.expedited_extended);
    }

    function test_End_NonExpeditedDoesNotExtend() public {
        uint256 pid = _seedActive(ALICE, 10_000_000_000);
        (, uint64 endBefore,,) = gov.getProposalTimes(pid);
        vm.warp(block.timestamp + VOTING_PERIOD + 1);
        gov.endProposal(pid, 1e30); // below quorum
        // Did NOT extend — got rejected.
        assertEq(uint8(gov.getProposalStatus(pid)), uint8(Governance.ProposalStatus.Rejected));
        (, uint64 endAfter,,) = gov.getProposalTimes(pid);
        assertEq(endAfter, endBefore);
    }

    function test_End_ExpeditedAlreadyExtended_DoesNotReextend() public {
        uint256 pid = _seedExpedited(ALICE, 10_000_000_000);
        // First end: extends.
        vm.warp(block.timestamp + EXP_VOTING_PERIOD + 1);
        gov.endProposal(pid, 1e30);
        // Wait again — second end should reject, not extend a second time.
        (, uint64 endAfterFirst, uint64 delayedAfterFirst, uint64 expAfterFirst) = gov.getProposalTimes(pid);
        vm.warp(uint256(endAfterFirst) + 1);
        gov.endProposal(pid, 1e30);
        assertEq(uint8(gov.getProposalStatus(pid)), uint8(Governance.ProposalStatus.Rejected));
        (, uint64 endAfterSecond, uint64 delayedAfterSecond, uint64 expAfterSecond) =
            gov.getProposalTimes(pid);
        // Times unchanged on a re-extension attempt.
        assertEq(endAfterSecond, endAfterFirst);
        assertEq(delayedAfterSecond, delayedAfterFirst);
        assertEq(expAfterSecond, expAfterFirst);
    }

    // ---------------------------------------------------------------
    // ExecuteProposal
    // ---------------------------------------------------------------

    function _passProposal(Governance.ProposalMessage[] memory msgs) internal returns (uint256 pid) {
        vm.prank(ALICE);
        pid = gov.submitProposal(_mkInput("T", "D", msgs, 10_000_000_000_000, 5_000_000_000_000_000, false));
        vm.prank(BOB);
        gov.castVote(pid, Governance.VoteOption.For, 80_000_000_000_000);
        vm.warp(block.timestamp + VOTING_PERIOD + 1);
        gov.endProposal(pid, 100_000_000_000_000);
        assertEq(uint8(gov.getProposalStatus(pid)), uint8(Governance.ProposalStatus.Passed));
    }

    function test_Execute_DispatchesMessages() public {
        Governance.ProposalMessage[] memory msgs = new Governance.ProposalMessage[](1);
        msgs[0] = Governance.ProposalMessage({
            target: address(sink),
            data: abi.encodeWithSelector(TargetSink.setValue.selector, uint256(42))
        });
        uint256 pid = _passProposal(msgs);
        vm.warp(block.timestamp + DELAY);
        gov.executeProposal(pid);
        assertEq(uint8(gov.getProposalStatus(pid)), uint8(Governance.ProposalStatus.Executed));
        assertEq(sink.lastValue(), 42);
    }

    function test_Execute_RejectsBeforeDelay() public {
        uint256 pid = _passProposal(_emptyMessages());
        vm.expectRevert(Governance.TooEarlyToExecute.selector);
        gov.executeProposal(pid);
    }

    function test_Execute_RejectsAfterExpiration() public {
        uint256 pid = _passProposal(_emptyMessages());
        vm.warp(block.timestamp + DELAY + EXPIRATION + 1);
        vm.expectRevert(Governance.ExpiredProposal.selector);
        gov.executeProposal(pid);
    }

    function test_Execute_RejectsNotPassed() public {
        uint256 pid = _seedActive(ALICE, 10_000_000_000);
        vm.warp(block.timestamp + VOTING_PERIOD + DELAY);
        vm.expectRevert(Governance.ProposalNotPassed.selector);
        gov.executeProposal(pid);
    }

    function test_Execute_RejectsUnknown() public {
        vm.expectRevert(abi.encodeWithSelector(Governance.ProposalNotFound.selector, uint256(99)));
        gov.executeProposal(99);
    }

    function test_Execute_RevertsOnTargetFailure() public {
        Governance.ProposalMessage[] memory msgs = new Governance.ProposalMessage[](1);
        msgs[0] = Governance.ProposalMessage({
            target: address(sink),
            data: abi.encodeWithSelector(TargetSink.maybeRevert.selector)
        });
        sink.setFail(true);
        uint256 pid = _passProposal(msgs);
        vm.warp(block.timestamp + DELAY);
        vm.expectRevert(abi.encodeWithSelector(Governance.ExecutionFailed.selector, uint256(0)));
        gov.executeProposal(pid);
    }

    // ---------------------------------------------------------------
    // RemoveCompletedProposal
    // ---------------------------------------------------------------

    function test_Remove_RejectedProposal() public {
        uint256 pid = _seedActive(ALICE, 10_000_000_000);
        vm.prank(BOB);
        gov.castVote(pid, Governance.VoteOption.Against, 100);
        vm.warp(block.timestamp + VOTING_PERIOD + 1);
        gov.endProposal(pid, 1e30);
        gov.removeCompletedProposal(pid);
        assertFalse(gov.isActive(pid));
    }

    function test_Remove_BySubmitter_PendingPath() public {
        uint256 pid = _seedPending(ALICE, 500_000_000);
        vm.prank(ALICE);
        gov.removeCompletedProposal(pid);
        assertFalse(gov.isPending(pid));
    }

    function test_Remove_AfterExpiration() public {
        uint256 pid = _passProposal(_emptyMessages());
        vm.warp(block.timestamp + DELAY + EXPIRATION + 1);
        // Anyone can remove after expiration.
        gov.removeCompletedProposal(pid);
        assertFalse(gov.isActive(pid));
    }

    function test_Remove_RejectsActiveByNonSubmitter() public {
        uint256 pid = _seedActive(ALICE, 10_000_000_000);
        vm.prank(BOB);
        vm.expectRevert(Governance.CannotRemove.selector);
        gov.removeCompletedProposal(pid);
    }

    function test_Remove_RejectsUnknown() public {
        vm.expectRevert(abi.encodeWithSelector(Governance.ProposalNotFound.selector, uint256(123)));
        gov.removeCompletedProposal(123);
    }

    // ---------------------------------------------------------------
    // Quadratic voting
    // ---------------------------------------------------------------

    function test_Quadratic_AppliesIsqrt_OnSubmit() public {
        Governance.Config memory cfg = _baseCfg();
        cfg.quadratic_voting = true;
        Governance gov_q = new Governance(OWNER, GOVERNANCE, cfg);

        // 10_000_000_000 (1e10) → sqrt = 100_000.
        vm.prank(ALICE);
        gov_q.submitProposal(_mkInput("T", "D", _emptyMessages(), 10_000_000_000, 5_000_000_000_000_000, false));
        // 1e10 → sqrt 1e5; well below 2_000_000_000 → Pending.
        assertTrue(gov_q.isPending(1));
        Governance.Proposal memory p = gov_q.getPendingProposal(1);
        assertEq(p.aligned_power, MembraneMath.isqrt(10_000_000_000));
    }

    function test_Quadratic_AppliesIsqrt_OnVote() public {
        Governance.Config memory cfg = _baseCfg();
        cfg.quadratic_voting = true;
        Governance gov_q = new Governance(OWNER, GOVERNANCE, cfg);

        // Submitter has enough sqrt to start active.
        vm.prank(ALICE);
        // sqrt(5e18) > 2e9 threshold.
        gov_q.submitProposal(_mkInput("T", "D", _emptyMessages(), 5e18, 5_000_000_000_000_000, false));
        assertTrue(gov_q.isActive(1));

        vm.prank(BOB);
        gov_q.castVote(1, Governance.VoteOption.For, 9_000_000);
        (, uint256 forP,,,) = gov_q.getProposalPowers(1);
        assertEq(forP, MembraneMath.isqrt(9_000_000)); // 3000
    }

    // ---------------------------------------------------------------
    // Admin
    // ---------------------------------------------------------------

    function test_Initialize_OnlyOwner() public {
        Governance g = new Governance(OWNER, GOVERNANCE, _baseCfg());
        vm.prank(BOB);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        g.initialize(address(0xBEEF));
        vm.prank(OWNER);
        g.initialize(address(0xBEEF));
        assertEq(address(g.stakingVotingPower()), address(0xBEEF));
    }

    function test_Initialize_RevertsSecondCall() public {
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.AlreadyInitialized.selector);
        gov.initialize(address(0xBEEF));
    }

    function test_RenounceOwnership_BlocksSetters() public {
        vm.prank(OWNER);
        gov.renounceOwnership();
        assertEq(gov.owner(), address(0));
    }

    // ---------------------------------------------------------------
    // Timelocked config change
    // ---------------------------------------------------------------

    function test_ApplyConfig_SwapsConfig() public {
        Governance.Config memory next = _baseCfg();
        next.proposal_required_stake = 3_000_000_000;
        bytes32 fid = bytes32("governance.config");
        bytes memory data = abi.encode(next);
        vm.prank(OWNER);
        gov.requestConfigChange(fid, data);
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S);
        gov.executeConfigChange(fid);
        // verify — proposal_required_stake is field index 6 of Config
        (,,,,,, uint256 stake,,,) = gov.config();
        assertEq(stake, 3_000_000_000);
    }

    function test_ApplyConfig_UnknownField() public {
        bytes32 fid = bytes32("governance.bogus");
        vm.prank(OWNER);
        gov.requestConfigChange(fid, abi.encode(uint256(1)));
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S);
        vm.expectRevert();
        gov.executeConfigChange(fid);
    }

    function test_ApplyConfig_RejectsBadValue() public {
        Governance.Config memory bad = _baseCfg();
        bad.proposal_required_quorum = 0;
        bytes32 fid = bytes32("governance.config");
        vm.prank(OWNER);
        gov.requestConfigChange(fid, abi.encode(bad));
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S);
        vm.expectRevert(Governance.ConfigOutOfBounds.selector);
        gov.executeConfigChange(fid);
    }

    // ---------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------

    function test_Views_RevertOnUnknown() public {
        vm.expectRevert(abi.encodeWithSelector(Governance.ProposalNotFound.selector, uint256(0)));
        gov.getActiveProposal(0);
        vm.expectRevert(abi.encodeWithSelector(Governance.ProposalNotFound.selector, uint256(0)));
        gov.getPendingProposal(0);
        vm.expectRevert(abi.encodeWithSelector(Governance.ProposalNotFound.selector, uint256(0)));
        gov.getProposalStatus(0);
        vm.expectRevert(abi.encodeWithSelector(Governance.ProposalNotFound.selector, uint256(0)));
        gov.getProposalPowers(0);
        vm.expectRevert(abi.encodeWithSelector(Governance.ProposalNotFound.selector, uint256(0)));
        gov.getProposalTimes(0);
        vm.expectRevert(abi.encodeWithSelector(Governance.ProposalNotFound.selector, uint256(0)));
        gov.getMessageCount(0);
    }

    function test_Views_PendingPath() public {
        uint256 pid = _seedPending(ALICE, 500_000_000);
        Governance.Proposal memory p = gov.getPendingProposal(pid);
        assertEq(uint8(p.status), uint8(Governance.ProposalStatus.Pending));
        assertEq(gov.getMessageCount(pid), 0);
        (uint256 aligned,,,,) = gov.getProposalPowers(pid);
        assertEq(aligned, 500_000_000);
        (uint64 s, uint64 e,,) = gov.getProposalTimes(pid);
        assertEq(e - s, VOTING_PERIOD);
    }
}
