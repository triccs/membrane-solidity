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
            address manager,
            address depositor,
            address revenueDestination,
            uint256 vaultTokens,
            uint256 lastClaimedAt,
            uint256 startTime,
            bool exists
        );
    function pendingUnstakeVt(address user, bytes32 asset) external view returns (uint256);
}

/// @title  IFrontendLensSkin
/// @notice The HP-40 skin-in-the-game metric (`FrontendLens.managerSkin`,
///         contracts/lens/FrontendLens.sol:342). Published alongside every
///         cap vote per HP-41 guardrail (d).
interface IFrontendLensSkin {
    function managerSkin(address disco, address manager)
        external
        view
        returns (uint256 ownCapital, uint256 managedTvl, uint256 skinRatioWad);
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
///         asset. The averaging primitive mirrors LtvDisco's deposit-weighted
///         LTV (`assetTotalMbrn / assetTotalVT`) and CuratorRegistry's
///         AUM-weighted avoidance rate (Σ w·x / Σ w).
///
///         PORT-ONLY (N4): no Rust/CosmWasm analogue — honey-pot redesign,
///         docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md §A7 HP-41. No `.qnt` edit.
///
///         This is a SEPARATE contract by design: LtvDisco is EIP-170-red and
///         has no on-chain per-entity proposal storage or depositor
///         enumeration (the Rust per-slot vote vector lives off-chain, port
///         plan decision #4). The proposal ledger + voter set therefore live
///         here; LtvDisco is only READ, so its runtime size is unchanged.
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
///             governance;
///         (d) the HP-40 skin metric is published alongside every vote
///             (emitted in `CapVoted`, and returned by `voteOf`).
contract DiscoCapVoting {
    // -----------------------------------------------------------------
    // Immutable wiring
    // -----------------------------------------------------------------

    /// @notice The LtvDisco whose deposit weights + lock state drive the vote.
    ILtvDiscoCapViews public immutable disco;
    /// @notice The CDP that consumes the applied supply cap.
    ICdpCapSink public immutable cdp;
    /// @notice The HP-40 skin-metric lens (`FrontendLens`).
    IFrontendLensSkin public immutable lens;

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

    // -----------------------------------------------------------------
    // Vote ledger
    // -----------------------------------------------------------------

    /// @notice asset ⇒ voter ⇒ proposed cap (0 ⇒ no live proposal).
    mapping(bytes32 => mapping(address => uint256)) public proposedCap;
    /// @notice asset ⇒ append-only distinct voter set (LtvDisco exposes no
    ///         on-chain depositor enumeration, so the voter set is tracked
    ///         here; zero-weight / cleared voters are skipped at aggregation).
    mapping(bytes32 => address[]) internal _voters;
    mapping(bytes32 => mapping(address => bool)) internal _seen;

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

    event CapVoted(
        bytes32 indexed asset,
        address indexed voter,
        uint256 proposedCap,
        uint256 skinOwnCapital,
        uint256 skinManagedTvl,
        uint256 skinRatioWad
    );
    event VoteCleared(bytes32 indexed asset, address indexed voter);
    event CapApplied(bytes32 indexed asset, uint256 applied, uint256 weightedAverage, uint256 priorCap);

    // -----------------------------------------------------------------
    // Construction
    // -----------------------------------------------------------------

    constructor(address disco_, address cdp_, address lens_) {
        if (disco_ == address(0) || cdp_ == address(0) || lens_ == address(0)) revert ZeroAddress();
        disco = ILtvDiscoCapViews(disco_);
        cdp = ICdpCapSink(cdp_);
        lens = IFrontendLensSkin(lens_);
    }

    // -----------------------------------------------------------------
    // Voting
    // -----------------------------------------------------------------

    /// @notice Cast (or overwrite) a supply-cap proposal for `asset`. Requires
    ///         the caller to hold committed weight (guardrail a) — a just-
    ///         deposited or exiting voter is rejected. The HP-40 skin metric
    ///         is emitted alongside (guardrail d).
    function castVote(bytes32 asset, uint256 cap) external {
        if (cap == 0) revert ZeroCap();
        if (cap > MAX_VOTE_PROPOSAL) revert ProposalTooLarge(cap, MAX_VOTE_PROPOSAL);
        if (committedWeight(msg.sender, asset) == 0) revert NoCommittedStake(msg.sender, asset);

        if (!_seen[asset][msg.sender]) {
            _seen[asset][msg.sender] = true;
            _voters[asset].push(msg.sender);
        }
        proposedCap[asset][msg.sender] = cap;

        (uint256 own, uint256 tvl, uint256 ratio) = lens.managerSkin(address(disco), msg.sender);
        emit CapVoted(asset, msg.sender, cap, own, tvl, ratio);
    }

    /// @notice Withdraw the caller's live proposal for `asset`.
    function clearVote(bytes32 asset) external {
        proposedCap[asset][msg.sender] = 0;
        emit VoteCleared(asset, msg.sender);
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
    ///         of raw vault tokens across their deposits that are committed
    ///         (age ≥ COMMITMENT_PERIOD_S), minus VT reserved by a pending
    ///         unstake. The per-asset loss index is a common factor across all
    ///         of an asset's deposits, so it cancels in the weighted average —
    ///         raw VT is the correct, cheaper weight basis.
    function committedWeight(address voter, bytes32 asset) public view returns (uint256 w) {
        uint256 n = disco.userDepositKeysLength(voter, asset);
        for (uint256 i = 0; i < n; ++i) {
            bytes32 key = disco.userDepositKeysAt(voter, asset, i);
            (,,,, uint256 vt,, uint256 startTime, bool exists) = disco.backingDeposits(key);
            if (!exists) continue;
            // (a) fresh deposits carry no weight.
            if (startTime + COMMITMENT_PERIOD_S > block.timestamp) continue;
            w += vt;
        }
        uint256 pend = disco.pendingUnstakeVt(voter, asset);
        w = w > pend ? w - pend : 0;
    }

    /// @notice (d) The vote surface for a voter — proposal, live weight, and
    ///         the HP-40 skin metric, so a cap vote is never read without the
    ///         proposer's skin.
    function voteOf(bytes32 asset, address voter)
        external
        view
        returns (uint256 cap, uint256 weight, uint256 skinOwnCapital, uint256 skinManagedTvl, uint256 skinRatioWad)
    {
        cap = proposedCap[asset][voter];
        weight = committedWeight(voter, asset);
        (skinOwnCapital, skinManagedTvl, skinRatioWad) = lens.managerSkin(address(disco), voter);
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
            uint256 wght = committedWeight(v, asset);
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
