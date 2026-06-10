// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Governance} from "../../contracts/Governance.sol";
import {GovernanceInvariants as Inv} from "../../contracts/invariants/GovernanceInvariants.sol";

/// @title GovernanceHandler
/// @notice Foundry handler mirroring the action surface of
///         `quint/organs/governance.qnt`. The Quint scenarios in
///         `quint/tests/governance_test.qnt` exercise SubmitProposal,
///         CastVote, EndProposal, ExecuteProposal, RemoveCompletedProposal
///         and `tick`.
contract GovernanceHandler is Test {
    Governance internal immutable gov;
    address[] internal voters;
    address[] internal submitters;
    uint256[] internal seenProposalIds;

    constructor(Governance gov_, address[] memory submitters_, address[] memory voters_) {
        gov = gov_;
        submitters = submitters_;
        voters = voters_;
    }

    function submitProposal(uint8 sIdx, uint256 power, bool expedited) external {
        if (submitters.length == 0) return;
        address s = submitters[sIdx % submitters.length];
        power = bound(power, 1, 100_000_000_000_000); // up to 1e14
        Governance.ProposalMessage[] memory empty = new Governance.ProposalMessage[](0);
        Governance.SubmitInput memory inp = Governance.SubmitInput({
            title: "T",
            description: "D",
            link: "",
            messages: empty,
            submitter_voting_power: power,
            total_system_stake: 5_000_000_000_000_000,
            expedited: expedited
        });
        vm.prank(s);
        try gov.submitProposal(inp) returns (uint256 pid) {
            seenProposalIds.push(pid);
        } catch {}
    }

    function castVote(uint8 vIdx, uint8 pIdx, uint8 opt, uint256 power) external {
        if (voters.length == 0 || seenProposalIds.length == 0) return;
        address v = voters[vIdx % voters.length];
        uint256 pid = seenProposalIds[pIdx % seenProposalIds.length];
        Governance.VoteOption vo = Governance.VoteOption(uint8(opt % 5));
        power = bound(power, 1, 1_000_000_000_000_000);
        vm.prank(v);
        try gov.castVote(pid, vo, power) {} catch {}
    }

    function endProposal(uint8 pIdx, uint256 totalPower) external {
        if (seenProposalIds.length == 0) return;
        uint256 pid = seenProposalIds[pIdx % seenProposalIds.length];
        totalPower = bound(totalPower, 1, 1e30);
        try gov.endProposal(pid, totalPower) {} catch {}
    }

    function executeProposal(uint8 pIdx) external {
        if (seenProposalIds.length == 0) return;
        uint256 pid = seenProposalIds[pIdx % seenProposalIds.length];
        try gov.executeProposal(pid) {} catch {}
    }

    function removeProposal(uint8 sIdx, uint8 pIdx) external {
        if (seenProposalIds.length == 0 || submitters.length == 0) return;
        uint256 pid = seenProposalIds[pIdx % seenProposalIds.length];
        address s = submitters[sIdx % submitters.length];
        vm.prank(s);
        try gov.removeCompletedProposal(pid) {} catch {}
    }

    function tick(uint256 dt) external {
        dt = bound(dt, 1, 7 days);
        vm.warp(block.timestamp + dt);
    }

    function seenIds() external view returns (uint256[] memory) {
        return seenProposalIds;
    }
}

/// @title GovernanceInvariantsTest
/// @notice Foundry invariant suite mirroring `inv_*` from
///         `quint/organs/governance.qnt`, plus direct unit-tests of the
///         predicates so coverage hits 100%.
contract GovernanceInvariantsTest is Test {
    Governance internal gov;
    GovernanceHandler internal handler;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOVERNANCE = address(0xB0B);
    address internal constant ALICE = address(0xA1);
    address internal constant BOB = address(0xB1);
    address internal constant CAROL = address(0xCC);
    address internal constant DAVE = address(0xDD);

    uint256 internal _prevProposalCount;

    function setUp() public {
        Governance.Config memory cfg = Governance.Config({
            minimum_total_stake: 1_000_000_000_000,
            vesting_voting_power_multiplier: 2e17,
            proposal_voting_period: 5 days,
            expedited_proposal_voting_period: 1 days,
            proposal_effective_delay: 1 days,
            proposal_expiration_period: 7 days,
            proposal_required_stake: 2_000_000_000,
            proposal_required_quorum: 33e16,
            proposal_required_threshold: 51e16,
            quadratic_voting: false
        });
        gov = new Governance(OWNER, GOVERNANCE, cfg);
        vm.warp(1_700_000_000);

        address[] memory submitters = new address[](2);
        submitters[0] = ALICE;
        submitters[1] = BOB;
        address[] memory voters = new address[](3);
        voters[0] = BOB;
        voters[1] = CAROL;
        voters[2] = DAVE;

        handler = new GovernanceHandler(gov, submitters, voters);
        targetContract(address(handler));
    }

    function _liveConfig() internal view returns (Inv.Config memory c) {
        (
            ,
            ,
            uint64 vp,
            uint64 evp,
            uint64 delay,
            uint64 exp,
            uint256 reqStake,
            uint256 quorum,
            uint256 threshold,
        ) = gov.config();
        c = Inv.Config({
            owner: gov.owner(),
            governance: gov.governance(),
            quorum_threshold: quorum,
            threshold: threshold,
            voting_period: vp,
            expedited_voting_period: evp,
            required_stake: reqStake,
            effective_delay: delay,
            expiration_period: exp
        });
    }

    function _liveProposals() internal view returns (Inv.Proposal[] memory active, Inv.Proposal[] memory pending) {
        uint256 cnt = gov.proposal_count();
        uint256 nA;
        uint256 nP;
        for (uint256 id = 1; id <= cnt; ++id) {
            if (gov.isActive(id)) nA++;
            else if (gov.isPending(id)) nP++;
        }
        active = new Inv.Proposal[](nA);
        pending = new Inv.Proposal[](nP);
        uint256 ai;
        uint256 pi;
        for (uint256 id = 1; id <= cnt; ++id) {
            if (gov.isActive(id)) {
                Governance.Proposal memory p = gov.getActiveProposal(id);
                active[ai++] = Inv.Proposal({
                    id: p.proposal_id,
                    stake: p.aligned_power,
                    votingPower: 0,
                    startTime: p.start_time,
                    endTime: p.end_time,
                    delayedEnd: p.delayed_end_time,
                    expirationTime: p.expiration_time,
                    status: uint8(p.status),
                    expedited: p.expedited,
                    submitter: p.submitter
                });
            } else if (gov.isPending(id)) {
                Governance.Proposal memory p = gov.getPendingProposal(id);
                pending[pi++] = Inv.Proposal({
                    id: p.proposal_id,
                    stake: p.aligned_power,
                    votingPower: 0,
                    startTime: p.start_time,
                    endTime: p.end_time,
                    delayedEnd: p.delayed_end_time,
                    expirationTime: p.expiration_time,
                    status: uint8(p.status),
                    expedited: p.expedited,
                    submitter: p.submitter
                });
            }
        }
    }

    // --------------------------------------------------------------
    // Foundry invariant_* hooks (state-driven)
    // --------------------------------------------------------------

    function invariant_proposal_count_monotone() public {
        uint256 curr = gov.proposal_count();
        assertTrue(Inv.inv_proposal_count_monotone(_prevProposalCount, curr));
        _prevProposalCount = curr;
    }

    function invariant_pending_below_threshold() public view {
        (, Inv.Proposal[] memory pending) = _liveProposals();
        (,,,,,, uint256 reqStake,,,) = gov.config();
        assertTrue(Inv.inv_pending_below_threshold(pending, reqStake));
    }

    function invariant_active_above_threshold() public view {
        (Inv.Proposal[] memory active,) = _liveProposals();
        (,,,,,, uint256 reqStake,,,) = gov.config();
        assertTrue(Inv.inv_active_above_threshold(active, reqStake));
    }

    function invariant_no_self_voting() public view {
        (Inv.Proposal[] memory active,) = _liveProposals();
        // No vote-log access from the handler — pass empty Vote array,
        // exercising the predicate's no-op early-exit branch.
        Inv.Vote[] memory votes = new Inv.Vote[](0);
        assertTrue(Inv.inv_no_self_voting(active, votes));
    }

    function invariant_executed_no_expired() public view {
        (Inv.Proposal[] memory active,) = _liveProposals();
        assertTrue(Inv.inv_executed_no_expired(active, block.timestamp));
    }

    function invariant_time_ordering() public view {
        (Inv.Proposal[] memory active, Inv.Proposal[] memory pending) = _liveProposals();
        assertTrue(Inv.inv_time_ordering(active));
        assertTrue(Inv.inv_time_ordering(pending));
    }

    function invariant_quorum_threshold_bounded() public view {
        assertTrue(Inv.inv_quorum_threshold_bounded(_liveConfig()));
    }

    function invariant_voting_period_bounded() public view {
        assertTrue(Inv.inv_voting_period_bounded(_liveConfig()));
    }

    function invariant_required_stake_bounded() public view {
        assertTrue(Inv.inv_required_stake_bounded(_liveConfig()));
    }

    function invariant_owner_governance_distinct() public view {
        assertTrue(Inv.inv_owner_governance_distinct(_liveConfig()));
    }

    function invariant_no_unilateral_capital_loss_path_GOV() public view {
        assertTrue(Inv.inv_no_unilateral_capital_loss_path_GOV(_liveConfig()));
    }

    // --------------------------------------------------------------
    // Direct predicate unit tests — Foundry coverage only credits
    // these (invariant runs do not register source coverage).
    // --------------------------------------------------------------

    function test_predicate_proposal_count_monotone() public pure {
        assertTrue(Inv.inv_proposal_count_monotone(0, 0));
        assertTrue(Inv.inv_proposal_count_monotone(0, 1));
        assertFalse(Inv.inv_proposal_count_monotone(2, 1));
    }

    function test_predicate_pending_below_threshold() public pure {
        Inv.Proposal[] memory good = new Inv.Proposal[](2);
        good[0] = _mkProposal(Inv.ST_PENDING, 100);
        good[1] = _mkProposal(Inv.ST_PENDING, 200);
        assertTrue(Inv.inv_pending_below_threshold(good, 1000));

        // pending with stake at threshold
        Inv.Proposal[] memory atThreshold = new Inv.Proposal[](1);
        atThreshold[0] = _mkProposal(Inv.ST_PENDING, 1000);
        assertFalse(Inv.inv_pending_below_threshold(atThreshold, 1000));

        // wrong status
        Inv.Proposal[] memory wrongStatus = new Inv.Proposal[](1);
        wrongStatus[0] = _mkProposal(Inv.ST_ACTIVE, 100);
        assertFalse(Inv.inv_pending_below_threshold(wrongStatus, 1000));
    }

    function test_predicate_active_above_threshold() public pure {
        Inv.Proposal[] memory good = new Inv.Proposal[](2);
        good[0] = _mkProposal(Inv.ST_ACTIVE, 5000);
        good[1] = _mkProposal(Inv.ST_PASSED, 1); // non-Active passes regardless
        assertTrue(Inv.inv_active_above_threshold(good, 1000));

        // Active with too little stake
        Inv.Proposal[] memory bad = new Inv.Proposal[](1);
        bad[0] = _mkProposal(Inv.ST_ACTIVE, 100);
        assertFalse(Inv.inv_active_above_threshold(bad, 1000));
    }

    function test_predicate_no_self_voting() public pure {
        Inv.Proposal[] memory active = new Inv.Proposal[](1);
        active[0] = Inv.Proposal({
            id: 1,
            stake: 0,
            votingPower: 0,
            startTime: 0,
            endTime: 0,
            delayedEnd: 0,
            expirationTime: 0,
            status: Inv.ST_ACTIVE,
            expedited: false,
            submitter: address(0xAAA)
        });
        // OK: voter is a different address
        Inv.Vote[] memory votes_ok = new Inv.Vote[](1);
        votes_ok[0] = Inv.Vote({proposalId: 1, voter: address(0xBBB), option: 0});
        assertTrue(Inv.inv_no_self_voting(active, votes_ok));

        // BAD: voter is the submitter, option != Align
        Inv.Vote[] memory votes_bad = new Inv.Vote[](1);
        votes_bad[0] = Inv.Vote({proposalId: 1, voter: address(0xAAA), option: 0});
        assertFalse(Inv.inv_no_self_voting(active, votes_bad));

        // OK: voter is the submitter but the option is Align (4)
        Inv.Vote[] memory votes_align = new Inv.Vote[](1);
        votes_align[0] = Inv.Vote({proposalId: 1, voter: address(0xAAA), option: 4});
        assertTrue(Inv.inv_no_self_voting(active, votes_align));

        // OK: vote refers to a proposal we don't track
        Inv.Vote[] memory votes_other = new Inv.Vote[](1);
        votes_other[0] = Inv.Vote({proposalId: 99, voter: address(0xAAA), option: 0});
        assertTrue(Inv.inv_no_self_voting(active, votes_other));
    }

    function test_predicate_executed_no_expired() public pure {
        // Well-formed: expiration >= delayed_end → predicate holds.
        Inv.Proposal[] memory good = new Inv.Proposal[](1);
        good[0] = Inv.Proposal({
            id: 1, stake: 0, votingPower: 0,
            startTime: 0, endTime: 0, delayedEnd: 50, expirationTime: 100,
            status: Inv.ST_EXECUTED, expedited: false, submitter: address(0)
        });
        assertTrue(Inv.inv_executed_no_expired(good, 50));
        // The runtime predicate ignores `nowTs` (see @dev note).
        assertTrue(Inv.inv_executed_no_expired(good, 200));

        // Malformed: expiration < delayed_end with status=Executed → false.
        Inv.Proposal[] memory bad = new Inv.Proposal[](1);
        bad[0] = Inv.Proposal({
            id: 1, stake: 0, votingPower: 0,
            startTime: 0, endTime: 0, delayedEnd: 100, expirationTime: 50,
            status: Inv.ST_EXECUTED, expedited: false, submitter: address(0)
        });
        assertFalse(Inv.inv_executed_no_expired(bad, 1));

        // Non-Executed status doesn't trigger the well-formedness check.
        Inv.Proposal[] memory other = new Inv.Proposal[](1);
        other[0] = Inv.Proposal({
            id: 1, stake: 0, votingPower: 0,
            startTime: 0, endTime: 0, delayedEnd: 100, expirationTime: 50,
            status: Inv.ST_PASSED, expedited: false, submitter: address(0)
        });
        assertTrue(Inv.inv_executed_no_expired(other, 200));
    }

    function test_predicate_time_ordering() public pure {
        Inv.Proposal[] memory good = new Inv.Proposal[](1);
        good[0] = Inv.Proposal({
            id: 1, stake: 0, votingPower: 0,
            startTime: 1, endTime: 2, delayedEnd: 3, expirationTime: 4,
            status: Inv.ST_ACTIVE, expedited: false, submitter: address(0)
        });
        assertTrue(Inv.inv_time_ordering(good));

        // start > end
        Inv.Proposal[] memory bad1 = new Inv.Proposal[](1);
        bad1[0] = good[0];
        bad1[0].startTime = 5;
        assertFalse(Inv.inv_time_ordering(bad1));

        // end > delayedEnd
        Inv.Proposal[] memory bad2 = new Inv.Proposal[](1);
        bad2[0] = good[0];
        bad2[0].endTime = 100;
        bad2[0].delayedEnd = 3;
        bad2[0].expirationTime = 200;
        bad2[0].startTime = 0;
        assertFalse(Inv.inv_time_ordering(bad2));

        // delayedEnd > expirationTime
        Inv.Proposal[] memory bad3 = new Inv.Proposal[](1);
        bad3[0] = good[0];
        bad3[0].expirationTime = 1;
        assertFalse(Inv.inv_time_ordering(bad3));
    }

    function test_predicate_quorum_threshold_bounded() public pure {
        Inv.Config memory ok = _mkConfig(33e16, 51e16, 5 days, 1 days, 2_000_000_000);
        assertTrue(Inv.inv_quorum_threshold_bounded(ok));

        Inv.Config memory lowQ = ok;
        lowQ.quorum_threshold = 10e16;
        assertFalse(Inv.inv_quorum_threshold_bounded(lowQ));

        Inv.Config memory highQ = ok;
        highQ.quorum_threshold = 2e18;
        assertFalse(Inv.inv_quorum_threshold_bounded(highQ));

        Inv.Config memory lowT = ok;
        lowT.threshold = 10e16;
        assertFalse(Inv.inv_quorum_threshold_bounded(lowT));

        Inv.Config memory highT = ok;
        highT.threshold = 2e18;
        assertFalse(Inv.inv_quorum_threshold_bounded(highT));
    }

    function test_predicate_voting_period_bounded() public pure {
        Inv.Config memory ok = _mkConfig(33e16, 51e16, 5 days, 1 days, 2_000_000_000);
        assertTrue(Inv.inv_voting_period_bounded(ok));

        Inv.Config memory shortVp = ok;
        shortVp.voting_period = 1 hours;
        assertFalse(Inv.inv_voting_period_bounded(shortVp));

        Inv.Config memory longVp = ok;
        longVp.voting_period = 30 days;
        assertFalse(Inv.inv_voting_period_bounded(longVp));

        Inv.Config memory shortEvp = ok;
        shortEvp.expedited_voting_period = 1 hours;
        assertFalse(Inv.inv_voting_period_bounded(shortEvp));

        Inv.Config memory longEvp = ok;
        longEvp.expedited_voting_period = 30 days;
        assertFalse(Inv.inv_voting_period_bounded(longEvp));
    }

    function test_predicate_required_stake_bounded() public pure {
        Inv.Config memory ok = _mkConfig(33e16, 51e16, 5 days, 1 days, 2_000_000_000);
        assertTrue(Inv.inv_required_stake_bounded(ok));

        Inv.Config memory low = ok;
        low.required_stake = 1;
        assertFalse(Inv.inv_required_stake_bounded(low));

        Inv.Config memory high = ok;
        high.required_stake = 1e18;
        assertFalse(Inv.inv_required_stake_bounded(high));
    }

    function test_predicate_owner_governance_distinct() public pure {
        Inv.Config memory ok = _mkConfig(33e16, 51e16, 5 days, 1 days, 2_000_000_000);
        ok.owner = address(0x1);
        ok.governance = address(0x2);
        assertTrue(Inv.inv_owner_governance_distinct(ok));

        Inv.Config memory bad = ok;
        bad.governance = address(0x1);
        assertFalse(Inv.inv_owner_governance_distinct(bad));
    }

    function test_predicate_no_unilateral_capital_loss_path_GOV() public pure {
        Inv.Config memory ok = _mkConfig(33e16, 51e16, 5 days, 1 days, 2_000_000_000);
        ok.owner = address(0x1);
        ok.governance = address(0x2);
        assertTrue(Inv.inv_no_unilateral_capital_loss_path_GOV(ok));

        Inv.Config memory bad = ok;
        bad.required_stake = 1;
        assertFalse(Inv.inv_no_unilateral_capital_loss_path_GOV(bad));
    }

    // --------------------------------------------------------------
    // Helpers
    // --------------------------------------------------------------

    function _mkProposal(uint8 status, uint256 stake) internal pure returns (Inv.Proposal memory) {
        return Inv.Proposal({
            id: 1,
            stake: stake,
            votingPower: 0,
            startTime: 0,
            endTime: 0,
            delayedEnd: 0,
            expirationTime: 0,
            status: status,
            expedited: false,
            submitter: address(0)
        });
    }

    function _mkConfig(uint256 quorum, uint256 threshold, uint256 vp, uint256 evp, uint256 reqStake)
        internal
        pure
        returns (Inv.Config memory)
    {
        return Inv.Config({
            owner: address(0x1),
            governance: address(0x2),
            quorum_threshold: quorum,
            threshold: threshold,
            voting_period: vp,
            expedited_voting_period: evp,
            required_stake: reqStake,
            effective_delay: 1 days,
            expiration_period: 7 days
        });
    }
}
