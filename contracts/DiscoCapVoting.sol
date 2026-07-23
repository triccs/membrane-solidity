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
///         the live cap that the per-epoch rate limit bounds against.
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
///         (b) per-epoch cap-change rate limit — the applied cap moves at most
///             MAX_CAP_CHANGE_PER_EPOCH_WAD off the live CDP cap, at most once
///             per EPOCH_S;
///         (c) the code-immutable global hard ceiling
///             (`MembraneConstants.MAX_SUPPLY_CAP`) is never votable — the
///             applied cap is min(voted, ceiling), enforced here AND again at
///             the CDP write boundary (defense in depth);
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

    /// @notice (b) length of a cap-change epoch. The applied cap changes at
    ///         most once per epoch.
    uint256 public constant EPOCH_S = 7 days;

    /// @notice (b) max fraction (WAD) the applied cap may move off the live
    ///         CDP cap in a single epoch. 20%.
    uint256 public constant MAX_CAP_CHANGE_PER_EPOCH_WAD = 2e17;

    /// @notice Overflow-safety bound on an individual proposal. Well above the
    ///         global ceiling so guardrail (c) can still clamp an "above
    ///         ceiling" proposal, while keeping Σ(weight·cap) inside 256 bits.
    uint256 public constant MAX_VOTE_PROPOSAL = MembraneConstants.MAX_SUPPLY_CAP * 10;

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

    /// @notice asset ⇒ timestamp of the last applied cap (epoch anchor).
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
    error EpochNotElapsed(bytes32 asset, uint256 readyAt);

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
    ///         `asset` from live proposals and push it to the CDP. Enforces the
    ///         per-epoch cadence + rate limit (b) and the global ceiling (c).
    function applyCap(bytes32 asset) external returns (uint256 applied) {
        uint256 last = lastApplyAt[asset];
        // (b) at most one move per epoch.
        if (last != 0 && block.timestamp < last + EPOCH_S) revert EpochNotElapsed(asset, last + EPOCH_S);

        uint256 avg = _weightedAverage(asset);
        uint256 prior = _currentCdpCap(asset);
        applied = _clampToRateAndCeiling(avg, prior);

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

    /// @notice The cap `applyCap` would push right now (rate-limit + ceiling
    ///         applied), without mutating state or the epoch clock.
    function previewCap(bytes32 asset) external view returns (uint256) {
        return _clampToRateAndCeiling(_weightedAverage(asset), _currentCdpCap(asset));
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

    /// @dev (b) rate limit off the live CDP cap + (c) global ceiling clamp.
    function _clampToRateAndCeiling(uint256 avg, uint256 prior) internal pure returns (uint256 applied) {
        uint256 clamped;
        if (prior == 0) {
            // Genesis seed: no prior cap to bound against.
            clamped = avg;
        } else {
            uint256 delta =
                MembraneMath.mulRatio(prior, MAX_CAP_CHANGE_PER_EPOCH_WAD, MembraneConstants.DECIMAL_FRACTIONAL);
            uint256 up = prior + delta;
            uint256 lo = prior > delta ? prior - delta : 0;
            clamped = avg > up ? up : (avg < lo ? lo : avg);
        }
        // (c) the code-immutable global ceiling is never votable.
        applied = clamped > MembraneConstants.MAX_SUPPLY_CAP ? MembraneConstants.MAX_SUPPLY_CAP : clamped;
    }

    function _currentCdpCap(bytes32 asset) internal view returns (uint256) {
        uint256 idx = cdp.supplyCapIndex(asset);
        if (idx == 0) return 0;
        (, uint256 cap,,) = cdp.supplyCaps(idx - 1);
        return cap;
    }
}
