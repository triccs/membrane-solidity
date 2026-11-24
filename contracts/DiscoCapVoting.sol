// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MembraneConstants} from "./lib/Constants.sol";
import {MembraneMath} from "./lib/Math.sol";

/// @title  ILtvDiscoCapViews
/// @notice Minimal read slice of `contracts/LtvDisco.sol` consumed by the
///         cap vote. Every function below is a public / external getter on
///         the live LtvDisco.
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
    function assetOfDeposit(bytes32 key) external view returns (bytes32);
    function depositSlotOf(bytes32 key) external view returns (uint8 slot, uint64 epoch);
    function depositPendingVt(bytes32 key) external view returns (uint256);
    /// @dev One LTV slot pool: its MBRN, its vault tokens and its epoch. A
    ///      slash lowers `mbrnAmount`. A slash that wipes the slot bumps
    ///      `epoch` and zeroes `vt`.
    function slotOf(bytes32 asset, uint256 slot)
        external
        view
        returns (uint256 mbrnAmount, uint256 vt, uint256 revPerVt, uint64 epoch);
    /// @dev Bit `s` is set when slot `s` of `asset` holds MBRN.
    function slotBitmap(bytes32 asset) external view returns (uint256);
    /// @dev R136: the contract LtvDisco calls when a deposit changes.
    function capVoteHook() external view returns (address);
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
///         has no on-chain per-entity CAP-proposal storage. The proposals and
///         the tally live here. (Q83 put the LTV slot ladder itself back
///         on-chain in LtvDisco — port plan decision #4 is reversed — but a
///         cap proposal is a free number per voter, not a slot.)
///
///         R136 (owner 2026-11-23: "The 512 vote cap is clearly a bug no,
///         we'll always have more voters than that"): the vote counts EVERY
///         staker. There is no voter list and no bound on voters or deposits.
///         The tally is a pair of running sums for each (asset, LTV slot,
///         slot epoch), in vault tokens:
///             sumVtCap = Σ vt × cap        sumVt = Σ vt
///         over the counted deposits of that slot. One vault token of a slot
///         is worth `slot.mbrn / slot.vt` MBRN, the same for every deposit in
///         it. So
///             cap = Σ_slots rate × sumVtCap  /  Σ_slots rate × sumVt
///         and `applyCap` loops over the occupied slots only (at most 100),
///         never over voters. A slash changes `rate` and needs no per-voter
///         work. A slash that wipes a slot bumps its epoch, and the sums of
///         the dead epoch are never read again.
///         LtvDisco calls `onDepositChange` on every path that changes a
///         deposit's voting stake, its slot or its owner, so stake that
///         leaves or asks to leave stops counting in the same transaction.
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
    ///         (c) still has a clampable band, while keeping Σ(vt·cap) inside
    ///         256 bits: a proposal is < 2^132, so a slot's `sumVtCap` fits
    ///         while the slot's vault tokens stay under 2^124 (2.1e37). One
    ///         MBRN mints at most 1e9 vault tokens (LtvDisco's slot rate
    ///         floor), so that is 2.1e10 whole MBRN in ONE slot at the worst
    ///         rate. The sums use checked arithmetic: past that point a new
    ///         count reverts, an exit never does.
    uint256 public constant MAX_VOTE_PROPOSAL = MembraneConstants.SUPPLY_CAP_SANITY_BOUND * 10;

    // -----------------------------------------------------------------
    // Vote ledger
    // -----------------------------------------------------------------

    /// @notice asset ⇒ voter ⇒ proposed cap (0 ⇒ no live proposal).
    mapping(bytes32 => mapping(address => uint256)) public proposedCap;

    /// @notice R136 — what the tally holds for one deposit: the vault tokens
    ///         it counts, the cap they vote for, and the slot and slot epoch
    ///         whose sums hold them. `vt == 0` ⇒ the deposit is not counted.
    /// @dev    The cap is stored with the deposit so that taking the deposit
    ///         out of the sums never depends on what its owner proposes now.
    ///         `cap <= MAX_VOTE_PROPOSAL < 2^132`, so it fits uint136.
    struct Counted {
        uint256 vt;
        uint136 cap;
        uint8 slot;
        uint64 epoch;
    }

    /// @notice R136 — the running sums of one (asset, slot, slot epoch).
    struct Tally {
        uint256 sumVtCap;
        uint256 sumVt;
    }

    /// @dev asset ⇒ deposit key ⇒ its counted record.
    mapping(bytes32 => mapping(bytes32 => Counted)) internal _counted;
    /// @dev asset ⇒ `slot | epoch << 8` ⇒ the sums.
    mapping(bytes32 => mapping(uint256 => Tally)) internal _tally;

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
    /// @notice R136 — the LtvDisco does not call this contract on deposit
    ///         changes (`LtvDisco.capVoteHook` is not this address). Counting
    ///         a deposit then could keep stake counted after it left.
    error HookNotWired();
    /// @notice R136 — `onDepositChange` called by anyone but the LtvDisco.
    error NotDisco();

    event CapVoted(bytes32 indexed asset, address indexed voter, uint256 proposedCap);
    event VoteCleared(bytes32 indexed asset, address indexed voter);
    /// @notice R136 — the tally now counts `vt` vault tokens of deposit `key`
    ///         for `cap` (both 0 ⇒ the deposit left the tally).
    event DepositCounted(bytes32 indexed asset, bytes32 indexed key, uint256 vt, uint256 cap);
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
    /// @dev    R136: the vote counts every deposit the caller holds that is
    ///         committed now. The work is the caller's own (at most
    ///         `LtvDisco.MAX_USER_DEPOSITS_PER_ASSET` deposits) and does not
    ///         depend on how many others vote. A deposit that becomes
    ///         committed later is counted by the next `castVote`, or by
    ///         `syncVoter` / `sync`, which anyone may call.
    function castVote(bytes32 asset, uint256 cap) external {
        if (cap == 0) revert ZeroCap();
        if (cap > MAX_VOTE_PROPOSAL) revert ProposalTooLarge(cap, MAX_VOTE_PROPOSAL);
        _requireHookWired();
        proposedCap[asset][msg.sender] = cap;
        if (_syncVoter(asset, msg.sender) == 0) revert NoCommittedStake(msg.sender, asset);
        emit CapVoted(asset, msg.sender, cap);
    }

    /// @notice Withdraw the caller's live proposal for `asset`. Every deposit
    ///         of the caller leaves the tally.
    function clearVote(bytes32 asset) external {
        proposedCap[asset][msg.sender] = 0;
        _syncVoter(asset, msg.sender);
        emit VoteCleared(asset, msg.sender);
    }

    /// @notice R136 — bring the tally in line with the deposits of `voter`
    ///         under `asset`. Permissionless: it only ever makes the tally
    ///         equal to what LtvDisco holds now. Use it after a deposit of a
    ///         voter has aged past the commitment period.
    /// @return weight the MBRN weight the voter's deposits now count.
    function syncVoter(bytes32 asset, address voter) external returns (uint256 weight) {
        _requireHookWired();
        return _syncVoter(asset, voter);
    }

    /// @notice R136 — the same for named deposits. Permissionless. This is
    ///         also the repair path: if a `onDepositChange` call from LtvDisco
    ///         ever failed, `sync` on that deposit key sets its record right,
    ///         also when the deposit no longer exists.
    function sync(bytes32 asset, bytes32[] calldata keys) external {
        _requireHookWired();
        for (uint256 i = 0; i < keys.length; ++i) {
            _syncDeposit(asset, keys[i]);
        }
    }

    /// @notice R136 — LtvDisco calls this in the transaction that changes a
    ///         deposit: an unstake request, a completed or cancelled unstake,
    ///         a clawback, a slot move, a change of owner. `owner` is the
    ///         deposit's owner after the change (zero when it was removed).
    /// @dev    `owner` is only a hint that lets the common case return early:
    ///         a deposit that is not counted and whose owner has no proposal.
    ///         Whenever anything may change, the deposit is read from LtvDisco.
    function onDepositChange(bytes32 asset, bytes32 key, address owner) external {
        if (msg.sender != address(disco)) revert NotDisco();
        if (_counted[asset][key].vt == 0 && proposedCap[asset][owner] == 0) return;
        _syncDeposit(asset, key);
    }

    function _requireHookWired() internal view {
        if (disco.capVoteHook() != address(this)) revert HookNotWired();
    }

    function _syncVoter(bytes32 asset, address voter) internal returns (uint256 weight) {
        uint256 n = disco.userDepositKeysLength(voter, asset);
        for (uint256 i = 0; i < n; ++i) {
            weight += _syncDeposit(asset, disco.userDepositKeysAt(voter, asset, i));
        }
    }

    /// @dev Make the record of deposit `key` equal to what LtvDisco holds.
    ///      A deposit is counted when it exists under `asset`, is committed
    ///      (age ≥ COMMITMENT_PERIOD_S), its owner has a proposal and it has
    ///      voting MBRN (so its slot epoch is live). It counts the vault
    ///      tokens that are not reserved by an unstake request.
    /// @return weight the deposit's voting MBRN if it is counted, else 0.
    function _syncDeposit(bytes32 asset, bytes32 key) internal returns (uint256 weight) {
        uint256 vt;
        uint256 cap;
        uint8 slot;
        uint64 epoch;
        {
            (address owner,,, uint256 vaultTokens,, uint256 startTime, bool exists) = disco.backingDeposits(key);
            // (a) fresh deposits carry no weight.
            if (exists && startTime + COMMITMENT_PERIOD_S <= block.timestamp && disco.assetOfDeposit(key) == asset) {
                cap = proposedCap[asset][owner];
                if (cap != 0) {
                    weight = disco.depositVotingBalanceOf(key);
                    if (weight != 0) {
                        // weight != 0 ⇒ vaultTokens > the reserved part.
                        vt = vaultTokens - disco.depositPendingVt(key);
                        (slot, epoch) = disco.depositSlotOf(key);
                    }
                }
            }
        }
        if (vt == 0) {
            cap = 0;
            weight = 0;
        }

        Counted storage c = _counted[asset][key];
        uint256 oldVt = c.vt;
        if (oldVt == vt && (vt == 0 || (c.cap == cap && c.slot == slot && c.epoch == epoch))) return weight;

        if (oldVt != 0) {
            Tally storage t0 = _tally[asset][_bucket(c.slot, c.epoch)];
            t0.sumVtCap -= oldVt * c.cap;
            t0.sumVt -= oldVt;
        }
        if (vt != 0) {
            Tally storage t1 = _tally[asset][_bucket(slot, epoch)];
            // Checked: a product above 2^256 reverts this count, never an exit
            // (LtvDisco calls `onDepositChange` under try/catch).
            t1.sumVtCap += vt * cap;
            t1.sumVt += vt;
            c.vt = vt;
            c.cap = uint136(cap);
            c.slot = slot;
            c.epoch = epoch;
        } else {
            delete _counted[asset][key];
        }
        emit DepositCounted(asset, key, vt, cap);
    }

    function _bucket(uint256 slot, uint256 epoch) internal pure returns (uint256) {
        return slot | (epoch << 8);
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
    ///         R136: this is what the voter's vote WOULD count after a sync.
    ///         `countedWeight` is what the tally counts now.
    function committedWeight(address voter, bytes32 asset) public view returns (uint256 w) {
        uint256 n = disco.userDepositKeysLength(voter, asset);
        for (uint256 i = 0; i < n; ++i) {
            bytes32 key = disco.userDepositKeysAt(voter, asset, i);
            (,,,,, uint256 startTime, bool exists) = disco.backingDeposits(key);
            if (!exists) continue;
            // (a) fresh deposits carry no weight.
            if (startTime + COMMITMENT_PERIOD_S > block.timestamp) continue;
            w += disco.depositVotingBalanceOf(key);
        }
    }

    /// @notice R136 — the MBRN weight the tally counts for `voter` now: the
    ///         counted vault tokens of the deposits it holds, at each slot's
    ///         live rate. Never above `committedWeight`.
    function countedWeight(address voter, bytes32 asset) external view returns (uint256 w) {
        uint256 n = disco.userDepositKeysLength(voter, asset);
        for (uint256 i = 0; i < n; ++i) {
            Counted storage c = _counted[asset][disco.userDepositKeysAt(voter, asset, i)];
            uint256 cvt = c.vt;
            if (cvt == 0) continue;
            (uint256 slotMbrn, uint256 slotVt,, uint64 ep) = disco.slotOf(asset, c.slot);
            if (ep != c.epoch || slotVt == 0) continue;
            w += MembraneMath.mulRatio(cvt, slotMbrn, slotVt);
        }
    }

    /// @notice R136 — the counted record of one deposit.
    function countedOf(bytes32 asset, bytes32 key)
        external
        view
        returns (uint256 vt, uint256 cap, uint8 slot, uint64 epoch)
    {
        Counted storage c = _counted[asset][key];
        return (c.vt, c.cap, c.slot, c.epoch);
    }

    /// @notice R136 — the running sums of one (asset, slot, slot epoch).
    function slotTally(bytes32 asset, uint256 slot, uint64 epoch)
        external
        view
        returns (uint256 sumVtCap, uint256 sumVt)
    {
        Tally storage t = _tally[asset][_bucket(slot, epoch)];
        return (t.sumVtCap, t.sumVt);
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

    // -----------------------------------------------------------------
    // Internal
    // -----------------------------------------------------------------

    /// @dev R136. One pass over the OCCUPIED slots of `asset` (LtvDisco's
    ///      bitmap, at most 100 bits). No voter and no deposit is read, so the
    ///      gas does not depend on how many vote.
    ///
    ///          num = Σ_s floor(sumVtCap_s × mbrn_s / vt_s)
    ///          den = Σ_s floor(sumVt_s    × mbrn_s / vt_s)
    ///
    ///      Rounding: one floor per slot. The loop it replaces floored once
    ///      per deposit, so the two differ by at most
    ///      `1 + maxCap × (deposits + slots) / (den − deposits − slots)`.
    ///
    ///      `sumVt_s <= vt_s` always holds: a deposit counts at most the vault
    ///      tokens it holds in the slot's live epoch. If it ever did not (a
    ///      record went stale because a hook call failed), the slot's weight
    ///      is capped at the slot's own MBRN, so the tally can never count
    ///      more stake than the slot holds.
    function _weightedAverage(bytes32 asset) internal view returns (uint256) {
        uint256 bm = disco.slotBitmap(asset) >> 1;
        uint256 num;
        uint256 den;
        for (uint256 s = 1; bm != 0; ++s) {
            bool occupied = bm & 1 != 0;
            bm >>= 1;
            if (!occupied) continue;
            (uint256 slotMbrn, uint256 slotVt,, uint64 epoch) = disco.slotOf(asset, s);
            if (slotVt == 0) continue;
            Tally storage t = _tally[asset][_bucket(s, epoch)];
            uint256 sumVt = t.sumVt;
            if (sumVt == 0) continue;
            if (sumVt > slotVt) slotVt = sumVt;
            num += MembraneMath.mulRatio(t.sumVtCap, slotMbrn, slotVt);
            den += MembraneMath.mulRatio(sumVt, slotMbrn, slotVt);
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
