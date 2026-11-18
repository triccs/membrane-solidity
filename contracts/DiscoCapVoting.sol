// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MembraneConstants} from "./lib/Constants.sol";
import {MembraneMath} from "./lib/Math.sol";

/// @title  ILtvDiscoCapViews
/// @notice Minimal read slice of `contracts/LtvDisco.sol` consumed by the
///         cap-voting weight computation. Every function below is a public /
///         external getter on the live LtvDisco (auto-getters for the public
///         `backingDeposits` / `pendingUnstakeVt` mappings and the bounded
///         per-(user,asset) deposit-key enumerators). Reading them lets this
///         contract derive a voter's TIME-COMMITTED stake without LtvDisco
///         knowing anything about the vote — LtvDisco's bytecode is unchanged.
interface ILtvDiscoCapViews {
    function userDepositKeysLength(address user, bytes32 asset) external view returns (uint256);
    function userDepositKeysAt(address user, bytes32 asset, uint256 i) external view returns (bytes32);
    function backingDeposits(bytes32 key)
        external
        view
        returns (
            address user,
            address depositor,
            address revenueDestination,
            uint256 vaultTokens,
            uint256 lastClaimedAt,
            uint256 startTime,
            bool exists
        );
    /// @dev Q83: a deposit's effective MBRN at its LTV-slot rate, net of the
    ///      VT reserved by its active unstake requests; 0 for a deposit whose
    ///      slot was wiped by a slash.
    function depositVotingBalanceOf(bytes32 key) external view returns (uint256);
}

/// @title  ICdpCapSink
/// @notice The CDP supply-cap seam. `setVotedSupplyCap` is the SET-ONCE-wired
///         authorized-writer entrypoint added for HP-41 (gated by
///         `onlySupplyCapVoter` on the CDP side); the two read getters resolve
///         the live cap that the glide bounds against.
interface ICdpCapSink {
    function setVotedSupplyCap(bytes32 denom, uint256 cap) external;
    function supplyCapIndex(bytes32 denom) external view returns (uint256);
    function supplyCaps(uint256 i)
        external
        view
        returns (bytes32 asset_denom, uint256 cap, uint256 current, uint256 debt_total);
}

/// @title  DiscoCapVoting  (HP-41 — deposit-pro-rata supply-cap voting)
/// @notice Deposit-weighted supply-cap voting for CDP collateral assets.
///         "LTV is the PRICE of collateral risk, caps are the QUANTITY; the
///         same capital that eats collateral losses should set both." Each
///         voter proposes a supply cap for a `bytes32` collateral denom; the
///         applied cap is the deposit-weighted average of live proposals,
///         where weight is the voter's TIME-COMMITTED LtvDisco stake in that
///         asset. The averaging primitive mirrors LtvDisco's stake-weighted
///         slot LTV (Σ slot·mbrn / Σ mbrn, Q83) and CuratorRegistry's
///         AUM-weighted avoidance rate (Σ w·x / Σ w).
///
///         PORT-ONLY (N4): no Rust/CosmWasm analogue — honey-pot redesign,
///         docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md §A7 HP-41. No `.qnt` edit.
///
///         This is a SEPARATE contract by design: LtvDisco is EIP-170-red and
///         has no on-chain per-entity CAP-proposal storage or depositor
///         enumeration. The proposal ledger + voter set therefore live here;
///         LtvDisco is only READ. (Q83 put the LTV slot ladder itself back
///         on-chain in LtvDisco — port plan decision #4 is reversed — but a
///         cap proposal is a free number per voter, not a slot.)
///
///         Guardrails (all four, HP-41):
///         (a) vote weight from time-committed / locked deposits ONLY — a
///             deposit younger than COMMITMENT_PERIOD_S carries zero weight
///             (a whale cannot deposit → vote → exit), and VT reserved by a
///             pending unstake is excluded (stake on its way out);
///         (b) CONTINUOUS SYMMETRIC GLIDE, bounded at 20% / 7 days, with NO
///             per-call gate — the applied cap moves toward the voted average
///             by an allowance that ACCRUES with wall-clock time
///             (MAX_CAP_MOVE_PER_PERIOD_WAD per GLIDE_PERIOD_S, accrual capped
///             at one period), in BOTH directions. `applyCap` is therefore
///             freely callable by anyone at any time; the applied cap is a
///             TIME-INTEGRAL of the vote, so only SUSTAINED conviction moves
///             it (see `_glideToward`);
///         (c) `MembraneConstants.SUPPLY_CAP_SANITY_BOUND` is an
///             OVERFLOW-SANITY bound, NOT an economic ceiling — the applied
///             cap is min(voted, bound), enforced here AND again at the CDP
///             write boundary (defense in depth). It is set where only a bug
///             can reach it (`type(uint128).max`) precisely so that it never
///             becomes an unmovable economic wall in a system with no
///             governance.
///
///         (§6 RULED 2026-08-23: the former HP-40 manager-skin metric, once
///         published alongside every vote, is DELETED — the manager role is
///         gone; management moves to wrapper-vault families.)
contract DiscoCapVoting {
    // -----------------------------------------------------------------
    // Immutable wiring
    // -----------------------------------------------------------------

    /// @notice The LtvDisco whose deposit weights + lock state drive the vote.
    ILtvDiscoCapViews public immutable disco;
    /// @notice The CDP that consumes the applied supply cap.
    ICdpCapSink public immutable cdp;

    // -----------------------------------------------------------------
    // Guardrail parameters (code constants — none votable)
    // -----------------------------------------------------------------

    /// @notice (a) minimum deposit age to confer voting weight. Mirrors
    ///         LtvDisco's 14-day unstake cooldown: a fresh deposit is worth
    ///         zero, and exiting still costs the 14-day cooldown, so a
    ///         deposit→vote→exit whale is exposed ≥28 days.
    uint256 public constant COMMITMENT_PERIOD_S = 14 days;

    /// @notice (b) the reference period over which a full glide allowance
    ///         accrues. NOT a cadence: there is no epoch to wait for and no
    ///         slot to consume, only a rate.
    uint256 public constant GLIDE_PERIOD_S = 7 days;

    /// @notice (b) max fraction (WAD) of the live CDP cap the applied cap may
    ///         move per GLIDE_PERIOD_S — 20%, SYMMETRIC (up and down alike).
    ///         See `_glideToward` for why symmetry is load-bearing.
    uint256 public constant MAX_CAP_MOVE_PER_PERIOD_WAD = 2e17;

    /// @notice (b) ceiling on the accrual window: idle time is credited at most
    ///         ONE period's worth of allowance.
    ///
    ///         LOAD-BEARING. Without it an asset left un-cranked for a year
    ///         would bank ~52 periods of allowance and the next single call
    ///         could move the cap ~1000% in one block — precisely the instant
    ///         jump this design exists to prevent. Un-cranked time is not
    ///         conviction; it is absence.
    uint256 public constant MAX_ACCRUAL_S = GLIDE_PERIOD_S;

    /// @notice Overflow-safety bound on an individual proposal, re-based on the
    ///         sanity bound. Kept an order of magnitude above it so guardrail
    ///         (c) still has a clampable band, while keeping Σ(weight·cap)
    ///         inside 256 bits: a proposal is < 2^132, and `committedWeight` is
    ///         a sum of LtvDisco vault-token balances (MBRN-denominated, so far
    ///         below 2^100 for any real supply), hence each `weight·cap` term
    ///         is < 2^232 and ~2^24 voters can be summed before wrapping.
    uint256 public constant MAX_VOTE_PROPOSAL = MembraneConstants.SUPPLY_CAP_SANITY_BOUND * 10;

    /// @notice R61 — the most LtvDisco deposits one asset's vote may count,
    ///         summed over its voters. It bounds the work of `applyCap`.
    /// @dev    A GAS-SAFETY bound, not an economic one. `applyCap` reads every
    ///         voter and every deposit that voter's vote counts. With this
    ///         bound the worst case stays far under the per-transaction gas
    ///         cap (EIP-7825, 16,777,216), whoever votes: measured by
    ///         `test_R61_applyCap_worstCaseGas_staysUnderTheTxGasCap`.
    ///         Before it, the voter list only grew, a past voter was read for
    ///         ever, and one aged minimum deposit passed from address to
    ///         address made any number of dead voters: 3,860 of them put
    ///         `applyCap` over the cap and froze the asset's supply cap
    ///         (board R61, run 2026-11-13).
    ///         A voter holds as much of the bound as it has deposits when it
    ///         votes (at most `LtvDisco.MAX_USER_DEPOSITS_PER_ASSET`). When the
    ///         bound is reached, a voter with MORE committed weight takes the
    ///         place of one with less (`castVoteEvicting`), and anyone removes
    ///         a voter whose weight is zero (`pruneVoter`). So a place cannot
    ///         be held without stake, and the largest stakes always fit.
    uint256 public constant MAX_COUNTED_DEPOSITS = 512;

    // -----------------------------------------------------------------
    // Vote ledger
    // -----------------------------------------------------------------

    /// @notice asset ⇒ voter ⇒ proposed cap (0 ⇒ no live proposal).
    mapping(bytes32 => mapping(address => uint256)) public proposedCap;
    /// @notice asset ⇒ the voters with a live proposal (LtvDisco exposes no
    ///         on-chain depositor enumeration, so the voter set is tracked
    ///         here). R61: a real set — `clearVote`, `pruneVoter` and
    ///         `castVoteEvicting` remove from it — bounded through
    ///         `MAX_COUNTED_DEPOSITS`.
    mapping(bytes32 => address[]) internal _voters;
    /// @dev asset ⇒ voter ⇒ index in `_voters[asset]` plus one (0 ⇒ absent).
    mapping(bytes32 => mapping(address => uint256)) internal _voterSlot;
    /// @notice asset ⇒ voter ⇒ how many of the voter's deposits its vote
    ///         counts: the deposits it held when it last voted. Deposits
    ///         added later count after the voter votes again.
    mapping(bytes32 => mapping(address => uint256)) public countedDeposits;
    /// @notice asset ⇒ Σ `countedDeposits` over its voters. At most
    ///         `MAX_COUNTED_DEPOSITS`.
    mapping(bytes32 => uint256) public countedDepositsTotal;

    /// @notice asset ⇒ timestamp of the last cap MOVE. This is the glide
    ///         ACCRUAL ANCHOR, not an epoch anchor: allowance accrues from it
    ///         continuously and is consumed by the move that re-stamps it.
    mapping(bytes32 => uint256) public lastApplyAt;
    /// @notice asset ⇒ last applied cap (mirror of the value pushed to CDP).
    mapping(bytes32 => uint256) public appliedCap;

    // -----------------------------------------------------------------
    // Errors / events
    // -----------------------------------------------------------------

    error ZeroAddress();
    error ZeroCap();
    error ProposalTooLarge(uint256 cap, uint256 max);
    error NoCommittedStake(address voter, bytes32 asset);
    error NoLiveVotes(bytes32 asset);
    /// @notice R61 — the asset's vote already counts `MAX_COUNTED_DEPOSITS`
    ///         deposits. Use `castVoteEvicting`, or `pruneVoter` a dead voter.
    error VoterSetFull(bytes32 asset, uint256 wouldCount, uint256 max);
    /// @notice R61 — `voter` has no vote on `asset`.
    error NotAVoter(bytes32 asset, address voter);
    /// @notice R61 — a voter may only take the place of one with LESS weight.
    error EvictWeightNotLower(address voter, uint256 itsWeight, uint256 callerWeight);
    /// @notice R61 — `pruneVoter` on a voter that still has weight.
    error VoterStillLive(address voter, uint256 weight);

    event CapVoted(bytes32 indexed asset, address indexed voter, uint256 proposedCap);
    event VoteCleared(bytes32 indexed asset, address indexed voter);
    event VoterRemoved(bytes32 indexed asset, address indexed voter, address indexed by);
    event CapApplied(bytes32 indexed asset, uint256 applied, uint256 weightedAverage, uint256 priorCap);

    // -----------------------------------------------------------------
    // Construction
    // -----------------------------------------------------------------

    constructor(address disco_, address cdp_) {
        if (disco_ == address(0) || cdp_ == address(0)) revert ZeroAddress();
        disco = ILtvDiscoCapViews(disco_);
        cdp = ICdpCapSink(cdp_);
    }

    // -----------------------------------------------------------------
    // Voting
    // -----------------------------------------------------------------

    /// @notice Cast (or overwrite) a supply-cap proposal for `asset`. Requires
    ///         the caller to hold committed weight (guardrail a) — a just-
    ///         deposited or exiting voter is rejected.
    /// @dev    R61: reverts `VoterSetFull` when the vote would count more than
    ///         `MAX_COUNTED_DEPOSITS` deposits. Then use `castVoteEvicting`.
    function castVote(bytes32 asset, uint256 cap) external {
        _requireCapAndWeight(asset, cap);
        _castVote(asset, cap);
    }

    /// @notice R61 — `castVote`, after removing the named voters. Each must
    ///         have strictly LESS committed weight than the caller. A voter
    ///         whose stake has left has weight zero, so any staker removes it.
    /// @dev    The caller names whom to remove, so the cost is the caller's
    ///         own and does not grow with the size of the set.
    function castVoteEvicting(bytes32 asset, uint256 cap, address[] calldata evict) external {
        uint256 mine = _requireCapAndWeight(asset, cap);
        for (uint256 i = 0; i < evict.length; ++i) {
            address v = evict[i];
            if (v == msg.sender) continue;
            if (_voterSlot[asset][v] == 0) revert NotAVoter(asset, v);
            uint256 w = _countedWeight(v, asset);
            if (w >= mine) revert EvictWeightNotLower(v, w, mine);
            _removeVoter(asset, v);
        }
        _castVote(asset, cap);
    }

    /// @dev The checks `castVote` always made, in the order it made them.
    function _requireCapAndWeight(bytes32 asset, uint256 cap) internal view returns (uint256 w) {
        if (cap == 0) revert ZeroCap();
        if (cap > MAX_VOTE_PROPOSAL) revert ProposalTooLarge(cap, MAX_VOTE_PROPOSAL);
        w = committedWeight(msg.sender, asset);
        if (w == 0) revert NoCommittedStake(msg.sender, asset);
    }

    function _castVote(bytes32 asset, uint256 cap) internal {
        // The vote counts the deposits the voter holds NOW.
        uint256 n = disco.userDepositKeysLength(msg.sender, asset);
        uint256 total = countedDepositsTotal[asset] - countedDeposits[asset][msg.sender] + n;
        if (total > MAX_COUNTED_DEPOSITS) revert VoterSetFull(asset, total, MAX_COUNTED_DEPOSITS);
        countedDepositsTotal[asset] = total;
        countedDeposits[asset][msg.sender] = n;

        if (_voterSlot[asset][msg.sender] == 0) {
            _voters[asset].push(msg.sender);
            _voterSlot[asset][msg.sender] = _voters[asset].length;
        }
        proposedCap[asset][msg.sender] = cap;

        emit CapVoted(asset, msg.sender, cap);
    }

    /// @notice Withdraw the caller's live proposal for `asset`. R61: this
    ///         also takes the caller out of the voter set.
    function clearVote(bytes32 asset) external {
        if (_voterSlot[asset][msg.sender] != 0) _removeVoter(asset, msg.sender);
        proposedCap[asset][msg.sender] = 0;
        emit VoteCleared(asset, msg.sender);
    }

    /// @notice R61 — remove a voter whose counted weight is zero (its stake
    ///         left, moved to another address, or is on its way out).
    ///         Permissionless. A voter with weight cannot be removed this way.
    function pruneVoter(bytes32 asset, address voter) external {
        if (_voterSlot[asset][voter] == 0) revert NotAVoter(asset, voter);
        uint256 w = _countedWeight(voter, asset);
        if (w != 0) revert VoterStillLive(voter, w);
        _removeVoter(asset, voter);
    }

    /// @dev Swap-and-pop. Clears the proposal and returns the voter's part of
    ///      the deposit bound.
    function _removeVoter(bytes32 asset, address voter) internal {
        address[] storage vs = _voters[asset];
        uint256 idx = _voterSlot[asset][voter] - 1;
        uint256 last = vs.length - 1;
        if (idx != last) {
            address moved = vs[last];
            vs[idx] = moved;
            _voterSlot[asset][moved] = idx + 1;
        }
        vs.pop();
        delete _voterSlot[asset][voter];
        countedDepositsTotal[asset] -= countedDeposits[asset][voter];
        delete countedDeposits[asset][voter];
        delete proposedCap[asset][voter];
        emit VoterRemoved(asset, voter, msg.sender);
    }

    /// @notice Permissionless crank: recompute the deposit-weighted cap for
    ///         `asset` from live proposals and glide the live CDP cap toward it
    ///         by the allowance accrued since the last move (b), inside the
    ///         sanity bound (c).
    ///
    ///         There is NO cadence gate and NO slot to consume, so this is
    ///         freely callable by anyone at any time — that is deliberate, and
    ///         it is what removes the griefing surface a cadence gate creates.
    ///         Calling more often does not buy more movement; the allowance is
    ///         a function of elapsed time, not of call count.
    function applyCap(bytes32 asset) external returns (uint256 applied) {
        uint256 avg = _weightedAverage(asset);
        uint256 prior = _currentCdpCap(asset);
        applied = _glideToward(avg, prior, _accruedElapsed(asset));

        // NO-OP GUARD — LOAD-BEARING, do not remove. Its job is CORRECTNESS,
        // not anti-grief: stamping `lastApplyAt` on a call that moved nothing
        // would DISCARD the glide allowance accrued since the last real move,
        // so anyone could freeze a cap indefinitely by spamming zero-movement
        // cranks every block. Time only resets when movement is actually paid
        // out for it.
        if (applied == prior) return applied;

        // The move consumes the accrued allowance: re-anchor and start
        // accruing again from now, in whichever direction the vote next wants.
        lastApplyAt[asset] = block.timestamp;
        appliedCap[asset] = applied;
        cdp.setVotedSupplyCap(asset, applied);
        emit CapApplied(asset, applied, avg, prior);
    }

    // -----------------------------------------------------------------
    // Views
    // -----------------------------------------------------------------

    /// @notice (a) A voter's TIME-COMMITTED voting weight for `asset`: the sum
    ///         of the EFFECTIVE MBRN of their deposits that are committed
    ///         (age ≥ COMMITMENT_PERIOD_S), each net of the VT reserved by its
    ///         own pending unstakes.
    /// @dev    Q83: was raw vault tokens minus the user-level pending total.
    ///         That was valid only while one loss index covered every deposit
    ///         of an asset. LTV slots are separate share pools, so after a
    ///         slash one vault token is worth a different amount of MBRN in
    ///         each slot — and vault tokens minted in a heavily slashed slot
    ///         would be cheap weight. Effective MBRN is the stake at risk.
    function committedWeight(address voter, bytes32 asset) public view returns (uint256 w) {
        return _weightOver(voter, asset, type(uint256).max);
    }

    /// @notice R61 — the weight a voter's VOTE carries: the committed weight
    ///         of the deposits its vote counts (`countedDeposits`).
    function countedWeight(address voter, bytes32 asset) external view returns (uint256) {
        return _countedWeight(voter, asset);
    }

    function _countedWeight(address voter, bytes32 asset) internal view returns (uint256) {
        return _weightOver(voter, asset, countedDeposits[asset][voter]);
    }

    /// @dev Committed weight over the voter's first `maxDeposits` deposits.
    function _weightOver(address voter, bytes32 asset, uint256 maxDeposits) internal view returns (uint256 w) {
        uint256 n = disco.userDepositKeysLength(voter, asset);
        if (n > maxDeposits) n = maxDeposits;
        for (uint256 i = 0; i < n; ++i) {
            bytes32 key = disco.userDepositKeysAt(voter, asset, i);
            (,,,,, uint256 startTime, bool exists) = disco.backingDeposits(key);
            if (!exists) continue;
            // (a) fresh deposits carry no weight.
            if (startTime + COMMITMENT_PERIOD_S > block.timestamp) continue;
            w += disco.depositVotingBalanceOf(key);
        }
    }

    /// @notice The vote surface for a voter — proposal and live committed weight.
    function voteOf(bytes32 asset, address voter)
        external
        view
        returns (uint256 cap, uint256 weight)
    {
        cap = proposedCap[asset][voter];
        weight = committedWeight(voter, asset);
    }

    /// @notice The cap `applyCap` would push right now — glide allowance as of
    ///         this block plus the sanity bound — without mutating state or the
    ///         accrual anchor. There is no cadence to account for, so this is
    ///         exact: the returned value is always immediately applicable.
    function previewCap(bytes32 asset) external view returns (uint256) {
        return _glideToward(_weightedAverage(asset), _currentCdpCap(asset), _accruedElapsed(asset));
    }

    /// @notice (b) Seconds of glide allowance currently accrued for `asset`,
    ///         clamped to MAX_ACCRUAL_S. `lastApplyAt == 0` (never moved) is a
    ///         full period: the cap has had unbounded time to accrue, and the
    ///         clamp is what keeps that from being unbounded MOVEMENT.
    function accruedElapsed(bytes32 asset) external view returns (uint256) {
        return _accruedElapsed(asset);
    }

    /// @notice The raw deposit-weighted average of live proposals (pre-clamp).
    function weightedAverage(bytes32 asset) external view returns (uint256) {
        return _weightedAverage(asset);
    }

    function voterCount(bytes32 asset) external view returns (uint256) {
        return _voters[asset].length;
    }

    function voterAt(bytes32 asset, uint256 i) external view returns (address) {
        return _voters[asset][i];
    }

    // -----------------------------------------------------------------
    // Internal
    // -----------------------------------------------------------------

    function _weightedAverage(bytes32 asset) internal view returns (uint256) {
        address[] storage vs = _voters[asset];
        uint256 len = vs.length;
        uint256 num;
        uint256 den;
        for (uint256 i = 0; i < len; ++i) {
            address v = vs[i];
            uint256 c = proposedCap[asset][v];
            if (c == 0) continue;
            // R61: the deposits the vote counts, bounded over the set.
            uint256 wght = _countedWeight(v, asset);
            if (wght == 0) continue;
            num += wght * c;
            den += wght;
        }
        if (den == 0) revert NoLiveVotes(asset);
        return num / den;
    }

    function _accruedElapsed(bytes32 asset) internal view returns (uint256) {
        uint256 last = lastApplyAt[asset];
        if (last == 0) return MAX_ACCRUAL_S;
        uint256 e = block.timestamp - last;
        return e > MAX_ACCRUAL_S ? MAX_ACCRUAL_S : e;
    }

    /// @dev (b) CONTINUOUS SYMMETRIC GLIDE off the live CDP cap + (c) the
    ///      overflow-sanity clamp.
    ///
    ///          maxMove = prior · MAX_CAP_MOVE_PER_PERIOD_WAD · elapsed
    ///                    / (GLIDE_PERIOD_S · DECIMAL_FRACTIONAL)
    ///          applied = target > prior ? min(target, prior + maxMove)
    ///                                   : max(target, prior - maxMove)
    ///
    ///      THE PROPERTY THIS BUYS: the applied cap is a TIME-INTEGRAL of the
    ///      vote. Voting hard, cranking, and reverting the vote moves the cap
    ///      by one tick of elapsed allowance and nothing more, so TRANSIENT
    ///      vote manipulation is worthless — only SUSTAINED conviction moves a
    ///      cap. This is the same shape as `LtvDisco.queryAverageLTV`, where
    ///      the LTV is a continuous function of deposit state with no epoch and
    ///      no apply step. A cap vote needs the explicit glide only because it
    ///      has a degree of freedom the LTV lacks: the WEIGHT is capital-bound
    ///      but the VOTED NUMBER is free, so it can flip without moving any
    ///      capital.
    ///
    ///      DO NOT MAKE DECREASES INSTANT (owner ruling 2026-07-25, superseding
    ///      the asymmetric clamp shipped earlier the same day). Three reasons:
    ///      (1) the cap was never the risk-EXIT tool — WITHDRAWAL is. Cutting a
    ///      cap only blocks NEW borrowing; it does not touch a single unit of
    ///      existing debt, so the "instant crisis response" it appeared to buy
    ///      was largely illusory. (2) Instant movement in ANY direction is a
    ///      WEAPON: vote low, fire the cut, revote high. (3) Slow movement in
    ///      BOTH directions is the DISCIPLINING mechanism — if you cannot yank
    ///      a cap back, you do not vote near the edge of risk in the first
    ///      place.
    ///
    ///      Rate note: because allowance re-accrues from each move, cranking
    ///      continuously compounds slightly — the true bound over one period is
    ///      e^0.2 ≈ +22.1% / −18.1% rather than exactly ±20%. That is the
    ///      intended, deliberately loose reading of "20% per period"; what
    ///      matters is that no single call and no burst of calls can outrun the
    ///      clock.
    function _glideToward(uint256 target, uint256 prior, uint256 elapsed)
        internal
        pure
        returns (uint256 applied)
    {
        uint256 glided = target;
        // prior == 0 is the genesis seed: no prior cap to glide off, so the
        // first apply lands the voted value directly.
        if (prior != 0) {
            // maxMove ≤ prior · 20% < prior, so `prior - maxMove` cannot
            // underflow.
            uint256 maxMove = MembraneMath.mulRatio(
                MembraneMath.mulRatio(prior, MAX_CAP_MOVE_PER_PERIOD_WAD, MembraneConstants.DECIMAL_FRACTIONAL),
                elapsed,
                GLIDE_PERIOD_S
            );
            if (target > prior) {
                uint256 up = prior + maxMove;
                if (glided > up) glided = up;
            } else {
                uint256 down = prior - maxMove;
                if (glided < down) glided = down;
            }
        }
        // (c) overflow-sanity only — this must never bind economically.
        applied = glided > MembraneConstants.SUPPLY_CAP_SANITY_BOUND
            ? MembraneConstants.SUPPLY_CAP_SANITY_BOUND
            : glided;
    }

    function _currentCdpCap(bytes32 asset) internal view returns (uint256) {
        uint256 idx = cdp.supplyCapIndex(asset);
        if (idx == 0) return 0;
        (, uint256 cap,,) = cdp.supplyCaps(idx - 1);
        return cap;
    }
}
