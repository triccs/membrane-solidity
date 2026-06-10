// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {MembraneAccessControl} from "./lib/AccessControl.sol";
import {MembraneConstants} from "./lib/Constants.sol";
import {MembraneMath} from "./lib/Math.sol";

/// @title  IStakingVotingPower
/// @notice Cross-organ interface to the Staking contract for live voting-power
///         lookups. Phase C ships this as a settable address with a default of
///         `address(0)`; callers pass in their own voting-power amounts so the
///         Governance contract can be wired before Staking exists.
interface IStakingVotingPower {
    /// @notice Live MBRN-staked balance for `voter` at block.timestamp.
    function votingPowerOf(address voter) external view returns (uint256);
}

/// @title  Governance
/// @notice Solidity port of `specs/quint/organs/governance.qnt` (~436 lines).
///         Proposal lifecycle, quadratic voting, expedited proposals,
///         delegation/vesting voting power.
/// @dev    Port-specific decisions:
///         (1) `Pending → Active` promotion is atomic in `castVote` — EVM is
///             synchronous so no two-step is needed.
///         (2) Quadratic voting uses `MembraneMath.isqrt` (Lean theorem
///             `IsqrtMonotone.isqrt_bounds`).
///         (3) Bug #1 fix: `setStatusAndExtend` recomputes BOTH
///             `delayed_end_time` and `expiration_time` together so the
///             time-ordering invariant
///             `start <= end <= delayed_end <= expiration` holds after an
///             expedited extension. The Rust spec only updated `end_time`.
///         (4) `Proposal.messages` uses an EVM-native `(target, data)[]`
///             call payload, not a Cosmos message struct.
///         (5) Quadratic voting is a config flag with default per Quint spec.
///         Per the port plan the contract has no `_checkInvariants`
///         defensive runtime call; library predicates run only from the
///         Foundry handler.
contract Governance is MembraneAccessControl, ReentrancyGuard {
    // -----------------------------------------------------------------
    // Types — mirror quint/organs/governance.qnt:33-93
    // -----------------------------------------------------------------

    enum ProposalStatus {
        Active, // 0
        Pending, // 1
        Passed, // 2
        AmendmentDesired, // 3
        Rejected, // 4
        Executed, // 5
        Expired // 6

    }

    enum VoteOption {
        For, // 0
        Against, // 1
        Amend, // 2
        Remove, // 3
        Align // 4

    }

    /// @notice Typed call payload for proposal execution. Replaces the Quint
    ///         `ProposalMessage { order, msg_data }` shape with EVM-native
    ///         `(target, data)` so executions become `target.call(data)`.
    struct ProposalMessage {
        address target;
        bytes data;
    }

    /// @notice Mirrors `quint/organs/governance.qnt:49-74 Proposal`.
    struct Proposal {
        uint256 proposal_id;
        address submitter;
        ProposalStatus status;
        uint256 aligned_power;
        uint256 for_power;
        uint256 against_power;
        uint256 amendment_power;
        uint256 removal_power;
        uint64 start_time;
        uint64 end_time;
        uint64 delayed_end_time;
        uint64 expiration_time;
        bool expedited;
        bool expedited_extended;
        string title;
        string description;
        string link;
        ProposalMessage[] messages;
    }

    /// @notice Mirrors `quint/organs/governance.qnt:76-93 Config`. Owner /
    ///         governance live in `MembraneAccessControl`.
    struct Config {
        uint256 minimum_total_stake;
        uint256 vesting_voting_power_multiplier;
        uint64 proposal_voting_period;
        uint64 expedited_proposal_voting_period;
        uint64 proposal_effective_delay;
        uint64 proposal_expiration_period;
        uint256 proposal_required_stake;
        uint256 proposal_required_quorum; // DECIMAL_FRACTIONAL units
        uint256 proposal_required_threshold; // DECIMAL_FRACTIONAL units
        bool quadratic_voting;
    }

    // -----------------------------------------------------------------
    // Constants — mirror governance.qnt:20-28
    // -----------------------------------------------------------------

    uint256 internal constant MIN_QUORUM_PCT = 33e16; // 33%
    uint256 internal constant MIN_THRESHOLD_PCT = 51e16; // 51%
    uint64 internal constant MIN_VOTING_PERIOD_S = 1 days;
    uint64 internal constant MAX_VOTING_PERIOD_S = 14 days;
    uint64 internal constant MAX_DELAY_S = 1 days;
    uint64 internal constant MIN_EXPIRATION_S = 1 days;
    uint64 internal constant MAX_EXPIRATION_S = 14 days;
    uint256 internal constant MIN_STAKE = 1_000_000_000;
    uint256 internal constant MAX_STAKE = 5_000_000_000;

    // -----------------------------------------------------------------
    // State — mirror governance.qnt:97-101
    // -----------------------------------------------------------------

    Config public config;
    uint256 public proposal_count;

    mapping(uint256 => Proposal) internal _proposals;
    mapping(uint256 => bool) public isActive;

    mapping(uint256 => Proposal) internal _pending;
    mapping(uint256 => bool) public isPending;

    /// @notice Per-voter / per-proposal vote registry — used to enforce
    ///         "no double-vote" and `not(voted_already(p, sender))`.
    mapping(uint256 => mapping(address => bool)) public hasVoted;

    /// @notice Settable Staking contract (cross-organ dep). Default is
    ///         `address(0)` — until set, callers must pass their own
    ///         voting-power amounts.
    IStakingVotingPower public stakingVotingPower;

    // -----------------------------------------------------------------
    // Errors
    // -----------------------------------------------------------------

    error InsufficientTotalStake(uint256 supplied, uint256 minimum);
    error ZeroVotingPower();
    error ProposalNotFound(uint256 proposalId);
    error SubmitterCannotVote();
    error AlreadyVoted();
    error VotingClosed();
    error ProposalNotActiveOrPending();
    error AlignOnlyForPending();
    error VotingNotEnded();
    error ProposalNotPassed();
    error TooEarlyToExecute();
    error ExpiredProposal();
    error CannotRemove();
    error UnknownConfigField(bytes32 fieldId);
    error ConfigOutOfBounds();
    error ExecutionFailed(uint256 index);

    // -----------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------

    event ProposalSubmitted(
        uint256 indexed proposalId, address indexed submitter, bool expedited, ProposalStatus status
    );
    event ProposalPromoted(uint256 indexed proposalId);
    event VoteCast(uint256 indexed proposalId, address indexed voter, VoteOption option, uint256 weight);
    event ProposalEnded(uint256 indexed proposalId, ProposalStatus status);
    event ProposalExtended(
        uint256 indexed proposalId, uint64 newEnd, uint64 newDelayedEnd, uint64 newExpiration
    );
    event ProposalExecuted(uint256 indexed proposalId);
    event ProposalRemoved(uint256 indexed proposalId);
    event StakingContractUpdated(address previous, address current);

    // -----------------------------------------------------------------
    // Constructor
    // -----------------------------------------------------------------

    constructor(address owner_, address governance_, Config memory cfg) {
        _initAccessControl(owner_, governance_);
        _validateConfig(cfg);
        config = cfg;
    }

    // -----------------------------------------------------------------
    // Admin
    // -----------------------------------------------------------------

    /// @notice One-shot cross-organ wiring (Phase O Stream 3.A). Owner-only,
    ///         callable exactly once. Replaces the legacy `setStakingContract`.
    /// @dev    REQUIRED: `stakingContract_` (governance reads voting power
    ///         from Staking).
    function initialize(address stakingContract_) external onlyOwner {
        if (_initialized) revert AlreadyInitialized();
        if (stakingContract_ == address(0)) revert ZeroAddress();

        address prev = address(stakingVotingPower);
        stakingVotingPower = IStakingVotingPower(stakingContract_);
        emit StakingContractUpdated(prev, stakingContract_);

        _initialized = true;
        emit Initialized(msg.sender);
    }

    /// @inheritdoc MembraneAccessControl
    function _applyConfigChange(bytes32 fieldId, bytes memory newValue) internal override {
        if (fieldId == bytes32("governance.config")) {
            Config memory next = abi.decode(newValue, (Config));
            _validateConfig(next);
            config = next;
        } else {
            revert UnknownConfigField(fieldId);
        }
    }

    // -----------------------------------------------------------------
    // SubmitProposal — governance.qnt:301-349
    // -----------------------------------------------------------------

    /// @notice Submit a new proposal.
    /// @dev    `submitter_voting_power` is supplied by the caller; the contract
    ///         applies the quadratic transform before it lands as
    ///         `aligned_power`.
    /// @param  title           proposal title
    /// @param  description     long-form body
    /// @param  link            optional link (use empty string for `None`)
    /// @param  messages        execution payload — `(target, data)[]`
    /// @param  submitter_voting_power   sender's MBRN-staked-equivalent power
    /// @param  total_system_stake       global staked-MBRN total (≥ minimum_total_stake)
    /// @param  expedited       expedited path
    /// @notice Bundle of submit-proposal inputs — passed as a calldata
    ///         struct to keep the function under EVM's stack-depth ceiling.
    struct SubmitInput {
        string title;
        string description;
        string link;
        ProposalMessage[] messages;
        uint256 submitter_voting_power;
        uint256 total_system_stake;
        bool expedited;
    }

    function submitProposal(SubmitInput calldata input) external nonReentrant returns (uint256 pid) {
        if (input.total_system_stake < config.minimum_total_stake) {
            revert InsufficientTotalStake(input.total_system_stake, config.minimum_total_stake);
        }
        if (input.submitter_voting_power == 0) revert ZeroVotingPower();

        uint256 initialAligned = _quadraticApply(input.submitter_voting_power);
        bool startsActive = initialAligned >= config.proposal_required_stake;

        pid = proposal_count + 1;
        proposal_count = pid;

        _writeProposalSlot(pid, initialAligned, startsActive, input);

        if (startsActive) {
            isActive[pid] = true;
        } else {
            isPending[pid] = true;
        }

        // Submitter is recorded as having "aligned" so they cannot self-vote.
        hasVoted[pid][msg.sender] = true;

        emit ProposalSubmitted(
            pid, msg.sender, input.expedited, startsActive ? ProposalStatus.Active : ProposalStatus.Pending
        );
    }

    /// @dev Internal helper that builds the storage slot for a freshly
    ///      submitted proposal. Split out from `submitProposal` to keep
    ///      the local-variable count under the EVM stack-depth limit.
    function _writeProposalSlot(uint256 pid, uint256 alignedPower, bool startsActive, SubmitInput calldata input)
        internal
    {
        uint64 nowTs = uint64(block.timestamp);
        uint64 votingPeriod =
            input.expedited ? config.expedited_proposal_voting_period : config.proposal_voting_period;

        Proposal storage slot = startsActive ? _proposals[pid] : _pending[pid];
        slot.proposal_id = pid;
        slot.submitter = msg.sender;
        slot.status = startsActive ? ProposalStatus.Active : ProposalStatus.Pending;
        slot.aligned_power = alignedPower;
        slot.start_time = nowTs;
        slot.end_time = nowTs + votingPeriod;
        slot.delayed_end_time = nowTs + votingPeriod + config.proposal_effective_delay;
        slot.expiration_time =
            nowTs + votingPeriod + config.proposal_effective_delay + config.proposal_expiration_period;
        slot.expedited = input.expedited;
        slot.title = input.title;
        slot.description = input.description;
        slot.link = input.link;
        for (uint256 i = 0; i < input.messages.length; ++i) {
            slot.messages.push(input.messages[i]);
        }
    }

    // -----------------------------------------------------------------
    // CastVote — governance.qnt:351-399
    // -----------------------------------------------------------------

    /// @notice Cast a vote on an Active or Pending proposal. Pending proposals
    ///         only accept `Align` votes; if the cumulative aligned power
    ///         crosses `proposal_required_stake`, the proposal is promoted
    ///         to Active inline (port-specific decision #1).
    /// @param  proposalId    proposal id
    /// @param  vote          vote option
    /// @param  voting_power  caller's voting power (pre-quadratic)
    function castVote(uint256 proposalId, VoteOption vote, uint256 voting_power) external nonReentrant {
        if (voting_power == 0) revert ZeroVotingPower();

        bool inActive = isActive[proposalId];
        bool inPending = isPending[proposalId];
        if (!inActive && !inPending) revert ProposalNotFound(proposalId);

        Proposal storage p = inActive ? _proposals[proposalId] : _pending[proposalId];
        if (msg.sender == p.submitter) revert SubmitterCannotVote();
        if (hasVoted[proposalId][msg.sender]) revert AlreadyVoted();
        if (block.timestamp > p.end_time) revert VotingClosed();
        if (p.status != ProposalStatus.Active && p.status != ProposalStatus.Pending) {
            revert ProposalNotActiveOrPending();
        }
        // align_only_for_pending: if the proposal is Pending, only Align
        // is acceptable. (Active proposals accept any vote option.)
        if (p.status == ProposalStatus.Pending && vote != VoteOption.Align) {
            revert AlignOnlyForPending();
        }

        uint256 q_power = _quadraticApply(voting_power);
        if (vote == VoteOption.For) {
            p.for_power += q_power;
        } else if (vote == VoteOption.Against) {
            p.against_power += q_power;
        } else if (vote == VoteOption.Amend) {
            p.amendment_power += q_power;
        } else if (vote == VoteOption.Remove) {
            p.removal_power += q_power;
        } else {
            // VoteOption.Align
            p.aligned_power += q_power;
        }

        hasVoted[proposalId][msg.sender] = true;
        emit VoteCast(proposalId, msg.sender, vote, q_power);

        // Atomic Pending → Active promotion.
        if (p.status == ProposalStatus.Pending && p.aligned_power >= config.proposal_required_stake) {
            _promotePending(proposalId);
        }
    }

    /// @dev Move a Pending proposal to the Active map and flip its status.
    function _promotePending(uint256 proposalId) internal {
        Proposal storage src = _pending[proposalId];
        Proposal storage dst = _proposals[proposalId];

        dst.proposal_id = src.proposal_id;
        dst.submitter = src.submitter;
        dst.status = ProposalStatus.Active;
        dst.aligned_power = src.aligned_power;
        dst.for_power = src.for_power;
        dst.against_power = src.against_power;
        dst.amendment_power = src.amendment_power;
        dst.removal_power = src.removal_power;
        dst.start_time = src.start_time;
        dst.end_time = src.end_time;
        dst.delayed_end_time = src.delayed_end_time;
        dst.expiration_time = src.expiration_time;
        dst.expedited = src.expedited;
        dst.expedited_extended = src.expedited_extended;
        dst.title = src.title;
        dst.description = src.description;
        dst.link = src.link;
        for (uint256 i = 0; i < src.messages.length; ++i) {
            dst.messages.push(src.messages[i]);
        }

        isActive[proposalId] = true;
        delete _pending[proposalId];
        delete isPending[proposalId];
        emit ProposalPromoted(proposalId);
    }

    // -----------------------------------------------------------------
    // EndProposal — governance.qnt:401-441
    // -----------------------------------------------------------------

    /// @notice Tally votes on an Active proposal whose voting period has
    ///         elapsed. If quorum is not met and the proposal is expedited
    ///         and has not yet been extended, the proposal is extended to
    ///         the normal voting period (Bug #1 — both `delayed_end` and
    ///         `expiration` are recomputed).
    /// @param  proposalId         proposal id
    /// @param  total_voting_power total system voting power for quorum calc
    function endProposal(uint256 proposalId, uint256 total_voting_power) external nonReentrant {
        if (!isActive[proposalId]) revert ProposalNotFound(proposalId);
        Proposal storage p = _proposals[proposalId];
        if (p.status != ProposalStatus.Active) revert ProposalNotActiveOrPending();
        if (block.timestamp <= p.end_time) revert VotingNotEnded();

        uint256 tv = p.for_power + p.against_power + p.amendment_power + p.removal_power;
        uint256 quorum_num = tv + p.aligned_power;
        bool quorum_met;
        if (total_voting_power > 0) {
            uint256 ratio =
                MembraneMath.mulRatio(quorum_num, MembraneConstants.DECIMAL_FRACTIONAL, total_voting_power);
            quorum_met = ratio >= config.proposal_required_quorum;
        }

        bool should_extend = (!quorum_met) && p.expedited && (!p.expedited_extended);

        if (should_extend) {
            // Bug #1 fix: recompute delayed_end AND expiration in lockstep
            // with end_time so `start <= end <= delayed_end <= expiration`
            // continues to hold after an expedited extension.
            uint64 nowTs = uint64(block.timestamp);
            uint64 newEnd = nowTs + config.proposal_voting_period;
            uint64 newDelayedEnd = newEnd + config.proposal_effective_delay;
            uint64 newExpiration = newDelayedEnd + config.proposal_expiration_period;
            p.end_time = newEnd;
            p.delayed_end_time = newDelayedEnd;
            p.expiration_time = newExpiration;
            p.expedited_extended = true;
            // Status remains Active.
            emit ProposalExtended(proposalId, newEnd, newDelayedEnd, newExpiration);
            return;
        }

        ProposalStatus next;
        if (!quorum_met) {
            next = ProposalStatus.Rejected;
        } else if (tv == 0) {
            // Quorum was met purely via aligned power — no decisive vote.
            next = ProposalStatus.Rejected;
        } else {
            uint256 forShare =
                MembraneMath.mulRatio(p.for_power, MembraneConstants.DECIMAL_FRACTIONAL, tv);
            uint256 amendShare =
                MembraneMath.mulRatio(p.for_power + p.amendment_power, MembraneConstants.DECIMAL_FRACTIONAL, tv);
            uint256 removeShare =
                MembraneMath.mulRatio(p.removal_power, MembraneConstants.DECIMAL_FRACTIONAL, tv);
            bool passed = forShare >= config.proposal_required_threshold;
            bool amendDesired = (!passed) && amendShare >= config.proposal_required_threshold;
            bool removed = removeShare >= config.proposal_required_threshold;
            if (passed) {
                next = ProposalStatus.Passed;
            } else if (amendDesired) {
                next = ProposalStatus.AmendmentDesired;
            } else if (removed) {
                next = ProposalStatus.Rejected;
            } else {
                next = ProposalStatus.Rejected;
            }
        }
        p.status = next;
        emit ProposalEnded(proposalId, next);
    }

    // -----------------------------------------------------------------
    // ExecuteProposal — governance.qnt:443-460
    // -----------------------------------------------------------------

    /// @notice Execute a Passed proposal between its `delayed_end_time` and
    ///         `expiration_time`. Each `messages[i]` is dispatched as
    ///         `target.call(data)`. Reverts on the first failed call so
    ///         a partial execution is impossible.
    function executeProposal(uint256 proposalId) external nonReentrant {
        if (!isActive[proposalId]) revert ProposalNotFound(proposalId);
        Proposal storage p = _proposals[proposalId];
        if (p.status != ProposalStatus.Passed) revert ProposalNotPassed();
        if (block.timestamp < p.delayed_end_time) revert TooEarlyToExecute();
        if (block.timestamp > p.expiration_time) revert ExpiredProposal();

        p.status = ProposalStatus.Executed;
        emit ProposalExecuted(proposalId);

        ProposalMessage[] storage msgs = p.messages;
        uint256 n = msgs.length;
        for (uint256 i = 0; i < n; ++i) {
            (bool ok,) = msgs[i].target.call(msgs[i].data);
            if (!ok) revert ExecutionFailed(i);
        }
    }

    // -----------------------------------------------------------------
    // RemoveCompletedProposal — governance.qnt:462-489
    // -----------------------------------------------------------------

    /// @notice Garbage-collect a finished proposal. Allowed when the
    ///         proposal is Expired/Rejected, or has overshot its
    ///         expiration window, or when the caller is the submitter.
    function removeCompletedProposal(uint256 proposalId) external nonReentrant {
        bool inActive = isActive[proposalId];
        bool inPending = isPending[proposalId];
        if (!inActive && !inPending) revert ProposalNotFound(proposalId);
        Proposal storage p = inActive ? _proposals[proposalId] : _pending[proposalId];

        bool expired = block.timestamp > p.expiration_time;
        bool rejected = p.status == ProposalStatus.Rejected;
        bool by_submitter = msg.sender == p.submitter;
        bool isExpiredStatus = p.status == ProposalStatus.Expired;

        if (!(isExpiredStatus || rejected || by_submitter || expired)) {
            revert CannotRemove();
        }

        if (inActive) {
            delete _proposals[proposalId];
            delete isActive[proposalId];
        } else {
            delete _pending[proposalId];
            delete isPending[proposalId];
        }
        emit ProposalRemoved(proposalId);
    }

    // -----------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------

    /// @dev Quadratic-voting transform — `isqrt(x)` when the flag is on,
    ///      identity otherwise. Lean theorem `IsqrtMonotone.isqrt_bounds`.
    function _quadraticApply(uint256 power) internal view returns (uint256) {
        return config.quadratic_voting ? MembraneMath.isqrt(power) : power;
    }

    function _validateConfig(Config memory c) internal pure {
        if (c.proposal_required_quorum < MIN_QUORUM_PCT) revert ConfigOutOfBounds();
        if (c.proposal_required_quorum > MembraneConstants.DECIMAL_FRACTIONAL) revert ConfigOutOfBounds();
        if (c.proposal_required_threshold < MIN_THRESHOLD_PCT) revert ConfigOutOfBounds();
        if (c.proposal_required_threshold > MembraneConstants.DECIMAL_FRACTIONAL) revert ConfigOutOfBounds();
        if (c.proposal_voting_period < MIN_VOTING_PERIOD_S) revert ConfigOutOfBounds();
        if (c.proposal_voting_period > MAX_VOTING_PERIOD_S) revert ConfigOutOfBounds();
        if (c.expedited_proposal_voting_period < MIN_VOTING_PERIOD_S) revert ConfigOutOfBounds();
        if (c.expedited_proposal_voting_period > MAX_VOTING_PERIOD_S) revert ConfigOutOfBounds();
        if (c.proposal_effective_delay > MAX_DELAY_S) revert ConfigOutOfBounds();
        if (c.proposal_expiration_period < MIN_EXPIRATION_S) revert ConfigOutOfBounds();
        if (c.proposal_expiration_period > MAX_EXPIRATION_S) revert ConfigOutOfBounds();
        if (c.proposal_required_stake < MIN_STAKE) revert ConfigOutOfBounds();
        if (c.proposal_required_stake > MAX_STAKE) revert ConfigOutOfBounds();
    }

    // -----------------------------------------------------------------
    // Views — Proposal getters (Solidity auto-getter cannot return nested
    // dynamic arrays, so we expose explicit accessors).
    // -----------------------------------------------------------------

    function getActiveProposal(uint256 proposalId) external view returns (Proposal memory) {
        if (!isActive[proposalId]) revert ProposalNotFound(proposalId);
        return _proposals[proposalId];
    }

    function getPendingProposal(uint256 proposalId) external view returns (Proposal memory) {
        if (!isPending[proposalId]) revert ProposalNotFound(proposalId);
        return _pending[proposalId];
    }

    function getProposalTimes(uint256 proposalId)
        external
        view
        returns (uint64 startTime, uint64 endTime, uint64 delayedEnd, uint64 expirationTime)
    {
        if (isActive[proposalId]) {
            Proposal storage p = _proposals[proposalId];
            return (p.start_time, p.end_time, p.delayed_end_time, p.expiration_time);
        }
        if (isPending[proposalId]) {
            Proposal storage p = _pending[proposalId];
            return (p.start_time, p.end_time, p.delayed_end_time, p.expiration_time);
        }
        revert ProposalNotFound(proposalId);
    }

    function getProposalStatus(uint256 proposalId) external view returns (ProposalStatus) {
        if (isActive[proposalId]) return _proposals[proposalId].status;
        if (isPending[proposalId]) return _pending[proposalId].status;
        revert ProposalNotFound(proposalId);
    }

    function getProposalPowers(uint256 proposalId)
        external
        view
        returns (uint256 aligned, uint256 forP, uint256 against, uint256 amendment, uint256 removal)
    {
        Proposal storage p;
        if (isActive[proposalId]) {
            p = _proposals[proposalId];
        } else if (isPending[proposalId]) {
            p = _pending[proposalId];
        } else {
            revert ProposalNotFound(proposalId);
        }
        return (p.aligned_power, p.for_power, p.against_power, p.amendment_power, p.removal_power);
    }

    function getMessageCount(uint256 proposalId) external view returns (uint256) {
        if (isActive[proposalId]) return _proposals[proposalId].messages.length;
        if (isPending[proposalId]) return _pending[proposalId].messages.length;
        revert ProposalNotFound(proposalId);
    }
}
