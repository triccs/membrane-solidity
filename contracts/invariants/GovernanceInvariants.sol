// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title GovernanceInvariants
/// @notice Solidity lifting of `val inv_*` from `specs/quint/organs/governance.qnt`.
/// @dev    Per-invariant classification (COST | FAIL-MODE):
///         - inv_proposal_count_monotone           : cheap     | revert
///         - inv_pending_below_threshold           : ghost     | log    (iterates proposals)
///         - inv_active_above_threshold            : ghost     | log    (iterates proposals)
///         - inv_no_self_voting                    : ghost     | log    (iterates votes)
///         - inv_executed_no_expired               : ghost     | log    (iterates proposals)
///         - inv_time_ordering                     : ghost     | log    (iterates proposals)
///         - inv_quorum_threshold_bounded          : cheap     | revert
///         - inv_voting_period_bounded             : cheap     | revert
///         - inv_required_stake_bounded            : cheap     | revert
///         - inv_owner_governance_distinct         : cheap     | revert
///         - inv_no_unilateral_capital_loss_path_GOV: cheap    | revert (composite)
library GovernanceInvariants {
    /// @notice Light-weight Proposal projection — only the fields the
    ///         invariants need. Source: `quint/organs/governance.qnt:49-74`.
    struct Proposal {
        uint256 id;
        uint256 stake; // aligned_power
        uint256 votingPower; // unused but kept for spec parity
        uint64 startTime;
        uint64 endTime;
        uint64 delayedEnd;
        uint64 expirationTime;
        uint8 status; // matches Governance.ProposalStatus enum order
        bool expedited;
        address submitter;
    }

    /// @notice Light-weight Vote projection.
    struct Vote {
        uint256 proposalId;
        address voter;
        uint8 option; // 0=For 1=Against 2=Amend 3=Remove 4=Align
    }

    /// @notice Light-weight Config projection — `quint/organs/governance.qnt:76-93`.
    struct Config {
        address owner;
        address governance;
        uint256 quorum_threshold;
        uint256 threshold;
        uint256 voting_period;
        uint256 expedited_voting_period;
        uint256 required_stake;
        uint256 effective_delay;
        uint256 expiration_period;
    }

    // Status codes — must match Governance.ProposalStatus enum
    uint8 internal constant ST_ACTIVE = 0;
    uint8 internal constant ST_PENDING = 1;
    uint8 internal constant ST_PASSED = 2;
    uint8 internal constant ST_AMEND_DESIRED = 3;
    uint8 internal constant ST_REJECTED = 4;
    uint8 internal constant ST_EXECUTED = 5;
    uint8 internal constant ST_EXPIRED = 6;

    // Spec-mirrored hard caps (governance.qnt:20-28)
    uint256 internal constant MIN_QUORUM_PCT = 33e16;
    uint256 internal constant MIN_THRESHOLD_PCT = 51e16;
    uint256 internal constant MAX_QUORUM = 1e18;
    uint256 internal constant MIN_VOTING_PERIOD = 1 days;
    uint256 internal constant MAX_VOTING_PERIOD = 14 days;
    uint256 internal constant MIN_STAKE = 1_000_000_000;
    uint256 internal constant MAX_REQUIRED_STAKE = 5_000_000_000;

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_proposal_count_monotone(uint256 prev, uint256 curr) internal pure returns (bool) {
        return curr >= prev;
    }

    /// COST: ghost (iterates pending) | FAIL-MODE: log
    /// Quint: `pending_proposals.keys().forall(id => p.status == Pending and
    ///         p.aligned_power < required_stake)`.
    function inv_pending_below_threshold(Proposal[] memory pending, uint256 requiredStake)
        internal
        pure
        returns (bool)
    {
        for (uint256 i = 0; i < pending.length; ++i) {
            if (pending[i].status != ST_PENDING) return false;
            if (pending[i].stake >= requiredStake) return false;
        }
        return true;
    }

    /// COST: ghost (iterates active) | FAIL-MODE: log
    /// Quint: `proposals.keys().forall(id => not(p.status == Active and
    ///         p.aligned_power < required_stake))`.
    function inv_active_above_threshold(Proposal[] memory active, uint256 requiredStake)
        internal
        pure
        returns (bool)
    {
        for (uint256 i = 0; i < active.length; ++i) {
            if (active[i].status == ST_ACTIVE && active[i].stake < requiredStake) return false;
        }
        return true;
    }

    /// COST: ghost (iterates votes) | FAIL-MODE: log
    /// Quint: submitter never appears in for/against/amendment/removal voter
    ///         sets of their own proposal.
    function inv_no_self_voting(Proposal[] memory active, Vote[] memory votes) internal pure returns (bool) {
        for (uint256 v = 0; v < votes.length; ++v) {
            // skip Align — submitter starts aligned by spec
            if (votes[v].option == 4) continue;
            for (uint256 p = 0; p < active.length; ++p) {
                if (active[p].id == votes[v].proposalId && active[p].submitter == votes[v].voter) {
                    return false;
                }
            }
        }
        return true;
    }

    /// COST: ghost (iterates proposals) | FAIL-MODE: log
    /// Quint: Executed proposals were executed before their expiration window.
    /// @dev   The on-chain `executeProposal` precondition `nowTs <= expiration`
    ///        is enforced at the call site, but post-execution time
    ///        continues to advance — so the literal Quint
    ///        `nowTs <= expirationTime` can flip to false later. The
    ///        runtime predicate therefore checks the well-formedness
    ///        consequence: an Executed proposal must have a valid
    ///        non-zero expiration window (i.e. it was reachable when
    ///        the call landed). The "absolute time" guard is enforced
    ///        at `executeProposal` and unit-tested separately.
    function inv_executed_no_expired(Proposal[] memory active, uint256 /* nowTs */ ) internal pure returns (bool) {
        for (uint256 i = 0; i < active.length; ++i) {
            if (active[i].status == ST_EXECUTED) {
                // expiration must be at or after delayed_end (precondition
                // for execution to have ever been allowed).
                if (active[i].expirationTime < active[i].delayedEnd) return false;
            }
        }
        return true;
    }

    /// COST: ghost (iterates proposals) | FAIL-MODE: log
    /// Quint: `start <= end <= delayed_end <= expiration` for every
    ///         tracked proposal.
    function inv_time_ordering(Proposal[] memory active) internal pure returns (bool) {
        for (uint256 i = 0; i < active.length; ++i) {
            Proposal memory p = active[i];
            if (p.startTime > p.endTime) return false;
            if (p.endTime > p.delayedEnd) return false;
            if (p.delayedEnd > p.expirationTime) return false;
        }
        return true;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_quorum_threshold_bounded(Config memory c) internal pure returns (bool) {
        return c.quorum_threshold >= MIN_QUORUM_PCT && c.quorum_threshold <= MAX_QUORUM
            && c.threshold >= MIN_THRESHOLD_PCT && c.threshold <= MAX_QUORUM;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_voting_period_bounded(Config memory c) internal pure returns (bool) {
        return c.voting_period >= MIN_VOTING_PERIOD && c.voting_period <= MAX_VOTING_PERIOD
            && c.expedited_voting_period >= MIN_VOTING_PERIOD
            && c.expedited_voting_period <= MAX_VOTING_PERIOD;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_required_stake_bounded(Config memory c) internal pure returns (bool) {
        return c.required_stake >= MIN_STAKE && c.required_stake <= MAX_REQUIRED_STAKE;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert
    function inv_owner_governance_distinct(Config memory c) internal pure returns (bool) {
        return c.owner != c.governance;
    }

    /// COST: cheap (≤2 SLOAD) | FAIL-MODE: revert (composite)
    function inv_no_unilateral_capital_loss_path_GOV(Config memory c) internal pure returns (bool) {
        return inv_quorum_threshold_bounded(c) && inv_voting_period_bounded(c)
            && inv_required_stake_bounded(c) && inv_owner_governance_distinct(c);
    }
}
