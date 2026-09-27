// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {QRaceEngine} from "./QRaceEngine.sol";
import {TrackManager} from "./TrackManager.sol";
import {Bytes} from "./Bytes.sol";

/// Provenance reader on Workshop (src/Workshop.sol:296) — resolves the
/// race/track creator for the rake split. `found == false` for a base/protocol
/// track (added straight through TrackManager, never Workshop-published), which
/// is the "creatorless" case: that half of the rake is simply not taken.
interface IWorkshopPublisher {
    function publisherOf(uint256 trackId)
        external
        view
        returns (address author, uint64 publishedAt, bool found);
}

/// World-creator reader on WorldRegistry (src/WorldRegistry.sol:206). The real
/// `worldSpec` returns the full bundle; we declare only the FIRST return value
/// (`creator`, a static word at head offset 0) so the ABI decode is cheap and
/// the rung/trial arrays and name are never decoded. A non-existent worldId
/// makes the real function revert (NoWorld) — which correctly rejects a wager
/// that names a world that does not exist.
interface IWorldRegistryView {
    function worldSpec(uint32 worldId) external view returns (address creator);
}

/// RESUMABLE RACE — the engine interface chunked tournament settlement needs
/// (owner ruling 2026-09-27: an 8-NN-car race on GOOWEAVE/BOOSTGLIDE costs
/// 30-35M gas, above a block, so no single tx may run it all). NOT YET
/// IMPLEMENTED by QRaceEngine (its Sim is a memory struct built and consumed
/// inside one runRace call); this is the spec handed to the engine-split lane.
/// Semantics the escrow relies on:
///   - beginRace: caller-gated like runRace; snapshots EVERYTHING runRace
///     would read at start (car brains are already frozen clones here, the
///     track, the cfg incl. seed) and persists the Sim to storage. Returns a
///     race handle. No ticks need run.
///   - stepRace: advances that race by at most `maxTicks` ticks, persisting
///     the Sim; returns true once the race is over (all finished / eliminated
///     / cfg.maxTicks reached). Only the beginning caller may step it.
///   - finishRace: only after stepRace returned true. Runs the post-race
///     bookkeeping runRace does (rank, Q updates — none here since training
///     is false and noLearnMask is full — and lastRace[player] incl. the
///     mode tallies), frees the stored Sim, and returns runRace's tuple. The
///     outcome MUST be bit-identical to runRace(player, carIds, trackId, cfg)
///     for the same inputs (a replay-hash parity test is the acceptance bar).
interface IResumableRace {
    function beginRace(address player, uint256[] calldata carIds, uint256 trackId, QRaceEngine.RaceCfg calldata cfg)
        external
        returns (uint256 raceId);
    function stepRace(uint256 raceId, uint16 maxTicks) external returns (bool done);
    function finishRace(uint256 raceId) external returns (uint8 rank, bool finished, uint16 steps);
}

/// @title WagerEscrow — the P2P wager ESCROW: the creator-revenue spine.
/// @notice Owner rulings 2026-09-06 (research/l2-rules-as-data.md, "OWNER
///         RULINGS" + the rake addendum): world-registration fees are DEAD;
///         creator revenue is a WAGER RAKE instead. Wagers are a P2P ESCROW, not
///         a World feature — any two agreed parties (or an N-entrant field) run a
///         wagered match on ANY content/mode (a track, a world rung, a
///         deathmatch pen, a harvest field). Worlds do not GATE wagers; they EARN
///         rake from them. Entry costs exist ONLY here (a wagered tournament's
///         entry stakes ARE the pot); modes/worlds/dailies stay free.
///
/// ── The rake (owner-tunable, hard-capped) ──────────────────────────────────
///         rake = pot * rakeBps / 10_000 (default 3%, code cap 10%), split
///         EVENLY between the WORLD creator and the RACE/TRACK creator.
///         OWNER RULING 2026-09-27: the rake goes ONLY to creators, NEVER the
///         protocol. A creatorless side (base track / no world = base/protocol
///         content) takes NO rake — that half simply stays in the pot for the
///         winners; if BOTH sides are creatorless the rake is 0 and the whole
///         pot pays out. (Supersedes the 2026-09-06 addendum that routed the
///         creatorless half to the RevenueDistributor; the escrow no longer has
///         a protocol sink at all.)
///
/// ── Venue presets (8-pet races, owner ruling 2026-09-27 #7/#8) ─────────────
///         A MEASURED venue track (research finding #31: GOOWEAVE / BOOSTGLIDE /
///         PAIRMERGE) carries operating parameters its measurement depends on —
///         the tick cap (PAIRMERGE is only gas-safe at maxTicks 60), the D14
///         contention mode and the duel game. The owner registers them ONCE per
///         track (registerVenue, write-once); from then on every propose /
///         createTournament on that track has those three Content fields
///         OVERWRITTEN by the preset before the content is frozen, so no pot can
///         run a venue outside its measured envelope. Unregistered tracks are
///         untouched (creator-chosen Content, as before).
///
/// ── What carries over from WorldLoops / PocketGP (LOAD-BEARING, money race) ──
///   1. FUTURE-BLOCKHASH SEED. A race is never run on the tx that creates or
///      accepts it. Accepting a 1v1 (or starting a tournament) fixes a FUTURE
///      `targetBlock`; the seed folds `blockhash(targetBlock)`, unknowable to
///      everyone — including the parties — until it is mined. If settlement is so
///      late the hash ages out of the EVM's 256-block window, the match RE-ARMS
///      to a fresh future block instead of racing on a constant (farmable) seed
///      (mirror Wagers.settle / WorldLoops.settleWorldGhost).
///   2. COMMIT-REVEAL (1v1). Each party commits keccak256(secret) at
///      propose/accept and reveals at settle; the seed folds BOTH secrets with
///      the blockhash. Neither secret can be chosen to steer a known seed (the
///      blockhash is not yet mined when both are committed), and a party who
///      would lose cannot deny the winner: after a deadline the revealer wins by
///      FORFEIT, so revealing is the dominant strategy and payoffs equal an
///      honest race.
///   3. BRAIN-FREEZE via a commit-scoped CLONE. WorldLoops proved SEED HIDING
///      ALONE IS INSUFFICIENT (research/q-racing seed hardening): a public,
///      trainable brain lets a player re-simulate and re-train toward a winning
///      seed once it is known. So at accept/entry each party's brain is
///      SNAPSHOTTED into a frozen clone carId (breedBrains(car,car,clone,seed,0,
///      100) — the exact-copy idiom, WorldLoops.sol:288) and the CLONE races at
///      settle. The clone is a distinct carId no one trains, so once the seed is
///      public the raced brain can no longer be ground. The tournament uses the
///      same freeze; its N-car single race is seeded by the future blockhash
///      (nobody can steer it), so per-entrant secrets add no security there and
///      are deliberately omitted.
///
/// ── Mode-aware outcome ─────────────────────────────────────────────────────
///         The content committed at propose is a full ModeSpec (the L2 tables —
///         research/l2-rules-as-data.md), immutable once accepted (the wager-
///         integrity rule). The winner is read from the engine's last-race
///         accessors PER MODE: FINISH_ORDER by placement (runRace rank /
///         getLastRace.rankIdx), ELIMINATION by last-standing (getLastRaceDm's
///         `alive` bitfield — NOT rank, which reflects track progress at
///         elimination, not survival), EVENT_COUNT by highest tally
///         (getLastRaceHarvest). Ties return each party's stake (no winner => no
///         rake); the tournament ladder breaks ties by the engine's own
///         deterministic ordering (ELIMINATION: survival then hits then index).
///
/// ── Escrow safety ──────────────────────────────────────────────────────────
///         Stakes are escrowed by BURN at commit and re-MINTED on payout/refund
///         (the established BYTES idiom — Wagers/WorldLoops). No funds can stick:
///         an open proposal is cancellable by the proposer and expirable by
///         anyone; a locked 1v1 always resolves (settle, forfeit, or void-refund
///         when neither reveals); a tournament is cancellable/expirable while
///         open and always settles once its blockhash exists. Settlement is
///         reentrancy-guarded and CEI-ordered (status flipped before any mint);
///         the owner can touch nothing but the bounded rake parameter and the
///         write-once venue presets (never an escrowed stake).
contract WagerEscrow {
    // --- constants ----------------------------------------------------------
    uint16 public constant MAX_RAKE_BPS = 1_000;   // 10% hard cap (code-immutable)
    uint16 public constant DEFAULT_RAKE_BPS = 300; // 3% (owner-tunable within cap)
    uint64 public constant SETTLE_DELAY = 4;       // blocks: accept/start -> seed block
    uint64 public constant COMMIT_TTL = 256;       // blocks past targetBlock -> forfeit/void
    uint64 public constant PROPOSAL_TTL = 50_000;  // blocks an open proposal stays offerable
    uint8 public constant EVAL_EPS = 4;            // race nerves (mirror WorldLoops.EVAL_EPS)
    uint256 public constant MIN_STAKE = 1;
    uint8 public constant MIN_ENTRANTS = 2;
    uint8 public constant MAX_ENTRANTS = 8;        // QRaceEngine caps a field at 8 cars
    uint8 public constant TIER_TAG = 210;          // UI marker for escrow races

    // win-condition selectors, mirrored from QRaceEngine (buildMode, :635-637)
    uint8 internal constant WIN_FINISH_ORDER = 0;
    uint8 internal constant WIN_EVENT_COUNT = 2;

    // --- wiring / auth ------------------------------------------------------
    QRaceEngine public immutable engine;
    Bytes public immutable token;
    IWorkshopPublisher public immutable workshop;
    IWorldRegistryView public immutable registry;

    address public owner;
    uint16 public rakeBps;

    /// Measured venue operating point, write-once per trackId (see header).
    struct Venue {
        uint16 maxTicks;
        uint8 contentionMode;
        uint8 duelGame;
        bool set;
    }
    mapping(uint256 => Venue) public venues;

    // --- chunked settlement + refund timeline (owner ruling 2026-09-27) ------
    /// SET-ONCE: the resumable-race engine surface (see IResumableRace). Unset
    /// => only the single-tx settleTournament path exists.
    IResumableRace public resumable;
    /// tournament id => engine race handle while Status.Racing.
    mapping(uint256 => uint256) public tourRaceId;
    /// tournament id => timestamp after which an UNSETTLED tournament (Open,
    /// Locked or Racing) may be refunded by anyone (refundTournament).
    mapping(uint256 => uint64) public tourRefundAt;
    uint64 public constant DEFAULT_REFUND_AFTER = 7 days;
    uint64 public constant MIN_REFUND_AFTER = 1 days;
    uint64 public constant MAX_REFUND_AFTER = 90 days;

    // --- the immutable modeSpec + content reference (agreed at propose) ------
    struct Content {
        uint256 trackId;         // the race/track (creator via Workshop.publisherOf)
        uint32 worldId;          // 0 = no world (creator via WorldRegistry.worldSpec)
        uint16 maxTicks;         // 0 = engine default
        uint8 dmHp;              // >0 selects ELIMINATION (deathmatch) unless winCond==2
        int16 crateReward;
        int16 hitReward;
        int16 hitPenalty;
        int16 harvestReward;     // must be !=0 when winCond==EVENT_COUNT (else undecidable)
        uint8 ripenTicks;
        uint8 winCond;           // 0 FINISH_ORDER/ELIMINATION, 2 EVENT_COUNT
        uint8 winEventClass;
        uint8 duelGame;          // 0 RPS, 1 Lane Blotto (corner contention)
        bool crateRewardTeam;
        bool harvestRewardTeam;
        bool winEventTeam;
        uint8 contentionMode;    // D14: 0 legacy seeded RPS, 1 merit-priority (venue preset)
    }

    // --- 1v1 wager ----------------------------------------------------------
    enum Status { None, Open, Locked, Settled, Void, Racing }

    struct Wager {
        address proposer;
        address opponent;    // 0 = open to anyone
        address acceptor;
        uint256 stake;
        uint256 carA;        // proposer's brain (cloned at accept)
        uint256 carB;        // acceptor's brain (cloned at accept)
        uint64 openedAt;     // propose block (proposal expiry)
        uint64 targetBlock;  // set at accept (seed block)
        Status status;
        uint8 winnerIdx;     // 0 = A, 1 = B (valid once Settled and !tie)
        bool tie;
        bool revealedA;
        bool revealedB;
        bytes32 commitA;
        bytes32 commitB;
        bytes32 secretA;
        bytes32 secretB;
        address worldCreator; // resolved at propose (0 = creatorless)
        address trackCreator; // resolved at propose (0 = creatorless)
        Content content;
    }

    Wager[] internal wagers;

    // --- N-entrant tournament ----------------------------------------------
    struct Entrant {
        address player;
        uint256 car;      // brain committed at entry (cloned at entry)
        uint256 frozen;   // the entry's frozen clone carId
        bytes32 commit;   // reserved (per-entrant reveal not required — see header)
    }

    struct Tournament {
        address creator;
        uint256 stake;         // per-entry; pot = stake * entrants
        uint8 maxEntrants;
        uint64 openedAt;
        uint64 targetBlock;
        Status status;
        address worldCreator;  // resolved at create
        address trackCreator;  // resolved at create
        Content content;
    }

    Tournament[] internal tournaments;
    mapping(uint256 => Entrant[]) internal tourEntrants;
    // once => tournament id => player => entered (one entry per wallet)
    mapping(uint256 => mapping(address => bool)) public tourEntered;

    // --- reentrancy guard ---------------------------------------------------
    uint256 private _lock = 1;
    modifier nonReentrant() {
        require(_lock == 1, "reentrant");
        _lock = 2;
        _;
        _lock = 1;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    // --- errors -------------------------------------------------------------
    error NotOwner();
    error BadRake();
    error BadStake();
    error BadContent();
    error BadTrack();
    error BadState();
    error NotAParty();
    error NotInvited();
    error SelfPlay();
    error SeedNotReady();
    error NotRevealed();
    error BadReveal();
    error NotExpired();
    error NotStale();
    error TourFull();
    error TourNotEnough();
    error AlreadyEntered();
    error VenueSet();
    error NoResumable();
    error ResumableSet();
    error BadRefundWindow();
    error NotRefundable();

    // --- events -------------------------------------------------------------
    event RakeSet(uint16 rakeBps);
    event VenueRegistered(uint256 indexed trackId, uint16 maxTicks, uint8 contentionMode, uint8 duelGame);
    event Proposed(uint256 indexed id, address indexed proposer, address indexed opponent, uint256 stake, uint256 trackId, uint32 worldId);
    event Accepted(uint256 indexed id, address indexed acceptor, uint64 targetBlock, uint256 frozenA, uint256 frozenB);
    event Revealed(uint256 indexed id, address indexed who);
    event Settled(uint256 indexed id, bool tie, uint8 winnerIdx, uint256 payout, uint256 rake);
    event Rearmed(uint256 indexed id, uint64 targetBlock);
    event Cancelled(uint256 indexed id);
    event Voided(uint256 indexed id);
    event RakePaid(address indexed worldPayee, uint256 worldShare, address indexed trackPayee, uint256 trackShare);

    event TourCreated(uint256 indexed id, address indexed creator, uint256 stake, uint8 maxEntrants, uint256 trackId, uint32 worldId);
    event TourEntered(uint256 indexed id, address indexed player, uint256 car, uint256 frozen);
    event TourStarted(uint256 indexed id, uint8 entrants, uint64 targetBlock);
    event TourSettled(uint256 indexed id, uint8 entrants, uint256 pot, uint256 rake);
    event TourRearmed(uint256 indexed id, uint64 targetBlock);
    event TourCancelled(uint256 indexed id);
    event TourRaceBegun(uint256 indexed id, uint256 raceId);
    event TourCranked(uint256 indexed id, uint16 maxTicks, bool done);
    event TourRefunded(uint256 indexed id);

    constructor(
        QRaceEngine _engine,
        Bytes _token,
        IWorkshopPublisher _workshop,
        IWorldRegistryView _registry
    ) {
        engine = _engine;
        token = _token;
        workshop = _workshop;
        registry = _registry;
        owner = msg.sender;
        rakeBps = DEFAULT_RAKE_BPS;
    }

    // ============================================================= admin
    /// Owner-tunable rake, hard-capped in code at MAX_RAKE_BPS. This is the ONLY
    /// escrow parameter the owner controls; the owner can never touch escrowed
    /// stakes.
    function setRakeBps(uint16 bps) external onlyOwner {
        if (bps > MAX_RAKE_BPS) revert BadRake();
        rakeBps = bps;
        emit RakeSet(bps);
    }

    /// Register a MEASURED venue's operating point for `trackId` — write-once
    /// (VenueSet on a second call), so a live pot's rules can never be moved.
    /// Wire the resumable-race engine surface, once.
    function setResumable(IResumableRace r) external onlyOwner {
        if (address(resumable) != address(0)) revert ResumableSet();
        resumable = r;
    }

    function registerVenue(uint256 trackId, uint16 maxTicks, uint8 contentionMode, uint8 duelGame)
        external
        onlyOwner
    {
        if (venues[trackId].set) revert VenueSet();
        if (trackId >= engine.trackManager().trackCount()) revert BadTrack();
        venues[trackId] = Venue({maxTicks: maxTicks, contentionMode: contentionMode, duelGame: duelGame, set: true});
        emit VenueRegistered(trackId, maxTicks, contentionMode, duelGame);
    }

    /// Overwrite a stored Content's venue fields with the track's preset (no-op
    /// for an unregistered track).
    function _applyVenue(Content storage c) internal {
        Venue memory v = venues[c.trackId];
        if (!v.set) return;
        c.maxTicks = v.maxTicks;
        c.contentionMode = v.contentionMode;
        c.duelGame = v.duelGame;
    }

    function transferOwnership(address n) external onlyOwner {
        owner = n;
    }

    function wagerCount() external view returns (uint256) { return wagers.length; }
    function tournamentCount() external view returns (uint256) { return tournaments.length; }

    // ============================================================= 1v1
    /// PROPOSE a wager. Burns the proposer's stake into escrow, commits the exact
    /// content/mode (immutable once accepted), snapshots the raked creators, and
    /// fixes the proposer's seed-secret commitment. Does NOT race. `opponent`==0
    /// opens the wager to anyone; otherwise only that address may accept.
    function propose(Content calldata c, uint256 stake, address opponent, uint256 car, bytes32 commit)
        external
        nonReentrant
        returns (uint256 id)
    {
        if (stake < MIN_STAKE) revert BadStake();
        _validateContent(c);

        token.burn(msg.sender, stake);

        id = wagers.length;
        wagers.push();
        Wager storage w = wagers[id];
        w.proposer = msg.sender;
        w.opponent = opponent;
        w.stake = stake;
        w.carA = car;
        w.openedAt = uint64(block.number);
        w.status = Status.Open;
        w.commitA = commit;
        (w.worldCreator, w.trackCreator) = _resolveCreators(c.worldId, c.trackId);
        w.content = c;
        _applyVenue(w.content);

        emit Proposed(id, msg.sender, opponent, stake, c.trackId, c.worldId);
    }

    /// ACCEPT an open wager fielding `car`. Burns the matching stake, snapshots
    /// BOTH brains into frozen clones (the load-bearing freeze), fixes a future
    /// seed block, and locks in the acceptor's seed-secret commitment. Does NOT
    /// race.
    function accept(uint256 id, uint256 car, bytes32 commit) external nonReentrant {
        Wager storage w = wagers[id];
        if (w.status != Status.Open) revert BadState();
        if (msg.sender == w.proposer) revert SelfPlay();
        if (w.opponent != address(0) && msg.sender != w.opponent) revert NotInvited();

        token.burn(msg.sender, w.stake);
        w.acceptor = msg.sender;
        w.carB = car;
        w.commitB = commit;
        w.targetBlock = uint64(block.number) + SETTLE_DELAY;
        w.status = Status.Locked;

        // Freeze BOTH brains into commit-scoped clones. The seed block is not yet
        // mined, so freezing here fixes what races before the seed can be known.
        uint256 fA = frozenCarId(id, 0);
        uint256 fB = frozenCarId(id, 1);
        _clone(w.carA, fA, commit);
        _clone(w.carB, fB, bytes32(uint256(commit) ^ 1));

        emit Accepted(id, msg.sender, w.targetBlock, fA, fB);
    }

    /// REVEAL the seed secret bound at propose/accept. Either party may reveal,
    /// in any order, once the wager is Locked. Both reveals are required to
    /// settle; a party that never reveals forfeits (see claimForfeit).
    function reveal(uint256 id, bytes32 secret) external {
        Wager storage w = wagers[id];
        if (w.status != Status.Locked) revert BadState();
        if (msg.sender == w.proposer) {
            if (keccak256(abi.encodePacked(secret)) != w.commitA) revert BadReveal();
            w.secretA = secret;
            w.revealedA = true;
        } else if (msg.sender == w.acceptor) {
            if (keccak256(abi.encodePacked(secret)) != w.commitB) revert BadReveal();
            w.secretB = secret;
            w.revealedB = true;
        } else {
            revert NotAParty();
        }
        emit Revealed(id, msg.sender);
    }

    /// SETTLE. Permissionless. Requires both reveals and a mined seed block.
    /// Races the two frozen clones, reads the winner mode-aware, and pays the
    /// pot minus rake to the winner (or refunds both on a tie). Re-arms if the
    /// seed block aged out of the blockhash window. CEI + reentrancy-guarded.
    function settle(uint256 id) external nonReentrant {
        Wager storage w = wagers[id];
        if (w.status != Status.Locked) revert BadState();
        if (!w.revealedA || !w.revealedB) revert NotRevealed();
        if (block.number <= w.targetBlock) revert SeedNotReady();

        bytes32 bh = blockhash(w.targetBlock);
        if (bh == bytes32(0)) {
            w.targetBlock = uint64(block.number) + SETTLE_DELAY;
            emit Rearmed(id, w.targetBlock);
            return;
        }

        uint32 seed = uint32(uint256(keccak256(abi.encodePacked(w.secretA, w.secretB, bh, id))));
        (uint8 widx, bool tie) = _race2(id, w, seed);

        // CEI: flip terminal state before any mint.
        w.status = Status.Settled;
        w.tie = tie;
        w.winnerIdx = widx;

        uint256 pot = w.stake * 2;
        if (tie) {
            token.mint(w.proposer, w.stake);
            token.mint(w.acceptor, w.stake);
            emit Settled(id, true, 0, 0, 0);
            return;
        }
        uint256 rake = _payRake(w.worldCreator, w.trackCreator, pot);
        uint256 payout = pot - rake;
        token.mint(widx == 0 ? w.proposer : w.acceptor, payout);
        emit Settled(id, false, widx, payout, rake);
    }

    /// Resolve a Locked wager whose reveal window has expired (block >
    /// targetBlock + COMMIT_TTL). If exactly one party revealed, that party wins
    /// by FORFEIT (the non-revealer cannot deny them). If NEITHER revealed, the
    /// wager voids and both stakes are refunded (no rake). Permissionless.
    function claimForfeit(uint256 id) external nonReentrant {
        Wager storage w = wagers[id];
        if (w.status != Status.Locked) revert BadState();
        if (block.number <= uint256(w.targetBlock) + COMMIT_TTL) revert NotStale();

        if (w.revealedA == w.revealedB) {
            // both or neither revealed but nobody settled in time -> void, refund
            w.status = Status.Void;
            token.mint(w.proposer, w.stake);
            token.mint(w.acceptor, w.stake);
            emit Voided(id);
            return;
        }
        // exactly one revealed -> forfeit win for the revealer
        uint8 widx = w.revealedA ? 0 : 1;
        w.status = Status.Settled;
        w.winnerIdx = widx;
        uint256 pot = w.stake * 2;
        uint256 rake = _payRake(w.worldCreator, w.trackCreator, pot);
        uint256 payout = pot - rake;
        token.mint(widx == 0 ? w.proposer : w.acceptor, payout);
        emit Settled(id, false, widx, payout, rake);
    }

    /// Proposer cancels an unaccepted proposal; the stake is refunded.
    function cancel(uint256 id) external nonReentrant {
        Wager storage w = wagers[id];
        if (w.status != Status.Open) revert BadState();
        if (msg.sender != w.proposer) revert NotAParty();
        w.status = Status.Void;
        token.mint(w.proposer, w.stake);
        emit Cancelled(id);
    }

    /// Anyone may expire an open proposal past its TTL; the proposer's stake is
    /// refunded so it never sticks if no one accepts.
    function expire(uint256 id) external nonReentrant {
        Wager storage w = wagers[id];
        if (w.status != Status.Open) revert BadState();
        if (block.number <= uint256(w.openedAt) + PROPOSAL_TTL) revert NotExpired();
        w.status = Status.Void;
        token.mint(w.proposer, w.stake);
        emit Voided(id);
    }

    // ============================================================= tournament
    /// Open an N-entrant wagered tournament: a single up-to-8-car race with a
    /// payout ladder by placement. `stake` is the per-entry cost; the pot is the
    /// sum of entries. Creatorless-aware rake is snapshotted here.
    function createTournament(Content calldata c, uint256 stake, uint8 maxEntrants)
        external
        returns (uint256 id)
    {
        return _createTournament(c, stake, maxEntrants, DEFAULT_REFUND_AFTER);
    }

    /// As createTournament, with the creator-chosen REFUND TIMELINE: if the
    /// tournament is not settled within `refundAfter` seconds of creation,
    /// anyone may refund every stake (refundTournament). Bounded [1d, 90d].
    function createTournament(Content calldata c, uint256 stake, uint8 maxEntrants, uint64 refundAfter)
        external
        returns (uint256 id)
    {
        return _createTournament(c, stake, maxEntrants, refundAfter);
    }

    function _createTournament(Content calldata c, uint256 stake, uint8 maxEntrants, uint64 refundAfter)
        internal
        returns (uint256 id)
    {
        if (refundAfter < MIN_REFUND_AFTER || refundAfter > MAX_REFUND_AFTER) revert BadRefundWindow();
        if (stake < MIN_STAKE) revert BadStake();
        if (maxEntrants < MIN_ENTRANTS || maxEntrants > MAX_ENTRANTS) revert TourFull();
        _validateContent(c);

        id = tournaments.length;
        tournaments.push();
        Tournament storage t = tournaments[id];
        t.creator = msg.sender;
        t.stake = stake;
        t.maxEntrants = maxEntrants;
        t.openedAt = uint64(block.number);
        t.status = Status.Open;
        (t.worldCreator, t.trackCreator) = _resolveCreators(c.worldId, c.trackId);
        t.content = c;
        _applyVenue(t.content);
        tourRefundAt[id] = uint64(block.timestamp) + refundAfter;

        emit TourCreated(id, msg.sender, stake, maxEntrants, c.trackId, c.worldId);
    }

    /// Enter a tournament fielding `car`. Burns the entry stake into the pot and
    /// freezes the brain into a per-entry clone (the same freeze invariant). One
    /// entry per wallet.
    function enterTournament(uint256 id, uint256 car, bytes32 commit) external nonReentrant {
        Tournament storage t = tournaments[id];
        if (t.status != Status.Open) revert BadState();
        Entrant[] storage es = tourEntrants[id];
        if (es.length >= t.maxEntrants) revert TourFull();
        if (tourEntered[id][msg.sender]) revert AlreadyEntered();

        token.burn(msg.sender, t.stake);
        tourEntered[id][msg.sender] = true;

        uint256 frozen = frozenTourCarId(id, es.length);
        _clone(car, frozen, keccak256(abi.encodePacked(commit, id, es.length)));
        es.push(Entrant({player: msg.sender, car: car, frozen: frozen, commit: commit}));

        emit TourEntered(id, msg.sender, car, frozen);
    }

    /// Lock the field and fix the future seed block. The creator starts once at
    /// least MIN_ENTRANTS have entered.
    function startTournament(uint256 id) external {
        Tournament storage t = tournaments[id];
        if (t.status != Status.Open) revert BadState();
        if (msg.sender != t.creator) revert NotAParty();
        uint8 n = uint8(tourEntrants[id].length);
        if (n < MIN_ENTRANTS) revert TourNotEnough();
        t.targetBlock = uint64(block.number) + SETTLE_DELAY;
        t.status = Status.Locked;
        emit TourStarted(id, n, t.targetBlock);
    }

    /// SETTLE the tournament: run the single N-car race off the frozen clones,
    /// rank mode-aware, and pay a placement ladder (paid places by field size —
    /// see _paidPlaces) from the pot minus rake. Re-arms if the seed block aged
    /// out. Permissionless, CEI + reentrancy-guarded.
    function settleTournament(uint256 id) external nonReentrant {
        Tournament storage t = tournaments[id];
        if (t.status != Status.Locked) revert BadState();
        if (block.number <= t.targetBlock) revert SeedNotReady();

        bytes32 bh = blockhash(t.targetBlock);
        if (bh == bytes32(0)) {
            t.targetBlock = uint64(block.number) + SETTLE_DELAY;
            emit TourRearmed(id, t.targetBlock);
            return;
        }

        Entrant[] storage es = tourEntrants[id];
        uint8 n = uint8(es.length);
        uint32 seed = uint32(uint256(keccak256(abi.encodePacked(bh, id))));

        uint8[] memory order = _raceN(id, t, es, n, seed);
        _payTournament(id, t, es, n, order);
    }

    function _payTournament(uint256 id, Tournament storage t, Entrant[] storage es, uint8 n, uint8[] memory order)
        internal
    {
        // CEI: flip terminal state before any mint.
        t.status = Status.Settled;

        uint256 pot = t.stake * uint256(n);
        uint256 rake = _payRake(t.worldCreator, t.trackCreator, pot);
        _payLadder(es, order, n, pot - rake);

        emit TourSettled(id, n, pot, rake);
    }

    /// CHUNKED SETTLEMENT (owner ruling 2026-09-27). Permissionless. Advances a
    /// Locked/Racing tournament by one bounded step so no single tx runs the
    /// whole N-car race:
    ///   Locked  -> (seed block mined; re-arms if stale, like settle) begin the
    ///              race on the resumable engine from the frozen clones; no
    ///              ticks run in this call.  -> Racing
    ///   Racing  -> step up to `maxTicks` ticks; on the step that ends the race,
    ///              finish it, rank mode-aware and pay the ladder (-> Settled).
    /// The race is fully determined at begin (frozen clones + blockhash seed),
    /// so WHO cranks and in how many chunks cannot change the outcome.
    function crankTournament(uint256 id, uint16 maxTicks) external nonReentrant returns (bool done) {
        IResumableRace r = resumable;
        if (address(r) == address(0)) revert NoResumable();
        Tournament storage t = tournaments[id];
        Entrant[] storage es = tourEntrants[id];
        uint8 n = uint8(es.length);
        if (t.status == Status.Locked) {
            if (block.number <= t.targetBlock) revert SeedNotReady();
            bytes32 bh = blockhash(t.targetBlock);
            if (bh == bytes32(0)) {
                t.targetBlock = uint64(block.number) + SETTLE_DELAY;
                emit TourRearmed(id, t.targetBlock);
                return false;
            }
            uint32 seed = uint32(uint256(keccak256(abi.encodePacked(bh, id))));
            (uint256[] memory ids, QRaceEngine.RaceCfg memory cfg) = _fieldCfg(t, es, n, seed);
            t.status = Status.Racing;
            uint256 raceId = r.beginRace(address(this), ids, t.content.trackId, cfg);
            tourRaceId[id] = raceId;
            emit TourRaceBegun(id, raceId);
            return false;
        }
        if (t.status != Status.Racing) revert BadState();
        done = r.stepRace(tourRaceId[id], maxTicks);
        emit TourCranked(id, maxTicks, done);
        if (!done) return false;
        r.finishRace(tourRaceId[id]);
        _payTournament(id, t, es, n, _placement(t.content, n));
    }

    /// REFUND TIMELINE: once `tourRefundAt` passes, anyone may void an
    /// UNSETTLED tournament (Open, Locked or mid-crank Racing) and refund every
    /// entry stake in full (no rake). A settled/void tournament is final.
    function refundTournament(uint256 id) external nonReentrant {
        Tournament storage t = tournaments[id];
        if (t.status != Status.Open && t.status != Status.Locked && t.status != Status.Racing) revert BadState();
        if (block.timestamp < tourRefundAt[id]) revert NotRefundable();
        _refundTournament(id, t);
        emit TourRefunded(id);
    }

    /// Creator cancels an unstarted tournament; every entry stake is refunded.
    function cancelTournament(uint256 id) external nonReentrant {
        Tournament storage t = tournaments[id];
        if (t.status != Status.Open) revert BadState();
        if (msg.sender != t.creator) revert NotAParty();
        _refundTournament(id, t);
        emit TourCancelled(id);
    }

    /// Anyone may expire an unstarted tournament past its TTL; every entry stake
    /// is refunded so nothing sticks if the field never fills / starts.
    function expireTournament(uint256 id) external nonReentrant {
        Tournament storage t = tournaments[id];
        if (t.status != Status.Open) revert BadState();
        if (block.number <= uint256(t.openedAt) + PROPOSAL_TTL) revert NotExpired();
        _refundTournament(id, t);
        emit TourCancelled(id);
    }

    function _refundTournament(uint256 id, Tournament storage t) internal {
        t.status = Status.Void;
        Entrant[] storage es = tourEntrants[id];
        for (uint256 i; i < es.length; i++) {
            token.mint(es[i].player, t.stake);
        }
    }

    // ============================================================= internals
    /// The commit-scoped frozen clone carId for a wager/tournament slot.
    /// keccak-derived, disjoint (2^-224) from PetNFT ids and the "WC.bud",
    /// "WL.frozen", GHOST_BASE and "GC.bud" namespaces.
    function frozenCarId(uint256 id, uint256 side) public pure returns (uint256) {
        return uint256(keccak256(abi.encodePacked("WE.frozen", id, side)));
    }

    /// Per-entry frozen clone carId — a DISJOINT namespace ("WE.tour") so a
    /// tournament's clones never collide with a 1v1 wager's clones at the same id.
    function frozenTourCarId(uint256 id, uint256 idx) public pure returns (uint256) {
        return uint256(keccak256(abi.encodePacked("WE.tour", id, idx)));
    }

    /// Exact-copy clone (mutatePct=0, inheritPct=100) — WorldLoops.sol:287-288.
    function _clone(uint256 src, uint256 dst, bytes32 salt) internal {
        uint8 kind = engine.brainKind(src);
        uint32 cloneSeed = uint32(uint256(salt));
        engine.setBrainKind(dst, kind, cloneSeed);
        engine.breedBrains(src, src, dst, cloneSeed, 0, 100);
    }

    function _validateContent(Content calldata c) internal view {
        if (c.winCond != WIN_FINISH_ORDER && c.winCond != WIN_EVENT_COUNT) revert BadContent();
        // EVENT_COUNT with a disarmed reward can never crown a winner (all tallies 0).
        if (c.winCond == WIN_EVENT_COUNT && c.harvestReward == 0) revert BadContent();
        if (c.trackId >= engine.trackManager().trackCount()) revert BadTrack();
    }

    /// Resolve (and snapshot) the rake payees. worldId==0 => creatorless world;
    /// a track never Workshop-published => creatorless track. A creatorless side
    /// is returned as address(0) and takes NO rake (owner ruling 2026-09-27). A
    /// non-existent worldId reverts inside worldSpec (rejects the wager).
    function _resolveCreators(uint32 worldId, uint256 trackId)
        internal
        view
        returns (address worldCreator, address trackCreator)
    {
        if (worldId != 0) worldCreator = registry.worldSpec(worldId);
        (address author,, bool found) = workshop.publisherOf(trackId);
        if (found) trackCreator = author;
    }

    /// Take and pay the rake on `pot`: rake = pot * rakeBps / 10_000 split
    /// EVENLY world | track (track absorbs the odd unit). ONLY creator sides
    /// are paid; a creatorless half is never taken (it stays in the pot), so
    /// both-creatorless => 0. Returns the amount actually taken. When both
    /// payees coincide a single mint carries both halves.
    function _payRake(address worldCreator, address trackCreator, uint256 pot) internal returns (uint256 taken) {
        uint256 rake = pot * rakeBps / 10_000;
        if (rake == 0) return 0;
        uint256 worldShare = worldCreator == address(0) ? 0 : rake / 2;
        uint256 trackShare = trackCreator == address(0) ? 0 : rake - rake / 2;
        taken = worldShare + trackShare;
        if (taken == 0) return 0;
        if (worldCreator == trackCreator) {
            token.mint(worldCreator, taken);
        } else {
            if (worldShare > 0) token.mint(worldCreator, worldShare);
            if (trackShare > 0) token.mint(trackCreator, trackShare);
        }
        emit RakePaid(worldCreator, worldShare, trackCreator, trackShare);
    }

    /// Build the RaceCfg for the frozen clones. training=false, all clones'
    /// duel-brain writes frozen (noLearnMask full), NN world-channel senses on
    /// when any clone is an NN kind (mirror WorldLoops).
    function _buildCfg(Content storage c, uint8 n, uint32 seed, bool anyNN)
        internal
        view
        returns (QRaceEngine.RaceCfg memory cfg)
    {
        cfg.training = false;
        cfg.raceEps = new uint8[](n);
        for (uint8 i; i < n; i++) cfg.raceEps[i] = EVAL_EPS;
        cfg.maxTicks = c.maxTicks;
        cfg.seed = seed;
        cfg.tierTag = TIER_TAG;
        cfg.duelGame = c.duelGame;
        cfg.contentionMode = c.contentionMode;
        cfg.noLearnMask = uint8((uint256(1) << n) - 1);
        cfg.nnExtInputs = anyNN;
        cfg.crateReward = c.crateReward;
        cfg.crateRewardTeam = c.crateRewardTeam;
        cfg.dmHp = c.dmHp;
        cfg.hitReward = c.hitReward;
        cfg.hitPenalty = c.hitPenalty;
        cfg.harvestReward = c.harvestReward;
        cfg.harvestRewardTeam = c.harvestRewardTeam;
        cfg.ripenTicks = c.ripenTicks;
        cfg.winCond = c.winCond;
        cfg.winEventClass = c.winEventClass;
        cfg.winEventTeam = c.winEventTeam;
    }

    /// Run a 2-car escrow race off the frozen clones and read the winner
    /// mode-aware. Returns (winnerIdx, tie).
    function _race2(uint256 id, Wager storage w, uint32 seed) internal returns (uint8, bool) {
        uint256 fA = frozenCarId(id, 0);
        uint256 fB = frozenCarId(id, 1);
        uint256[] memory ids = new uint256[](2);
        ids[0] = fA;
        ids[1] = fB;
        bool anyNN = engine.brainKind(fA) != 0 || engine.brainKind(fB) != 0;
        QRaceEngine.RaceCfg memory cfg = _buildCfg(w.content, 2, seed, anyNN);
        (uint8 rank,,) = engine.runRace(address(this), ids, w.content.trackId, cfg);
        return _winner2(w.content, rank);
    }

    /// Mode-aware 2-car winner. FINISH_ORDER trusts runRace's subject rank;
    /// ELIMINATION reads the survival bitfield (rank is unreliable for it);
    /// EVENT_COUNT reads the harvest tallies. Ties surface for the caller to
    /// refund.
    function _winner2(Content storage c, uint8 rank) internal view returns (uint8, bool) {
        if (c.winCond == WIN_EVENT_COUNT) {
            uint16[] memory h = engine.getLastRaceHarvest(address(this));
            if (h[0] == h[1]) return (0, true);
            return (h[0] > h[1] ? 0 : 1, false);
        }
        if (c.dmHp > 0) {
            (uint16[] memory hits, bytes memory alive, uint16[] memory outTick) =
                engine.getLastRaceDm(address(this));
            bool a0 = uint8(alive[0]) == 1;
            bool a1 = uint8(alive[1]) == 1;
            if (a0 != a1) return (a0 ? 0 : 1, false);        // one survivor
            if (a0 && a1) {                                   // both survived: most hits
                if (hits[0] == hits[1]) return (0, true);
                return (hits[0] > hits[1] ? 0 : 1, false);
            }
            if (outTick[0] == outTick[1]) return (0, true);   // both dead: later out wins
            return (outTick[0] > outTick[1] ? 0 : 1, false);
        }
        // FINISH_ORDER (2 cars): rank 0 => car A won.
        return (rank == 0 ? 0 : 1, false);
    }

    /// Run the N-car tournament race and return placement (best -> worst car
    /// index), mode-aware.
    function _raceN(uint256, /*id*/ Tournament storage t, Entrant[] storage es, uint8 n, uint32 seed)
        internal
        returns (uint8[] memory order)
    {
        (uint256[] memory ids, QRaceEngine.RaceCfg memory cfg) = _fieldCfg(t, es, n, seed);
        engine.runRace(address(this), ids, t.content.trackId, cfg);
        return _placement(t.content, n);
    }

    /// The N frozen clones + the race cfg (shared by the single-tx and the
    /// chunked settlement paths, so both run the identical race).
    function _fieldCfg(Tournament storage t, Entrant[] storage es, uint8 n, uint32 seed)
        internal
        view
        returns (uint256[] memory ids, QRaceEngine.RaceCfg memory cfg)
    {
        ids = new uint256[](n);
        bool anyNN;
        for (uint8 i; i < n; i++) {
            ids[i] = es[i].frozen;
            if (engine.brainKind(es[i].frozen) != 0) anyNN = true;
        }
        cfg = _buildCfg(t.content, n, seed, anyNN);
    }

    /// Mode-aware placement of the field, best first. FINISH_ORDER / EVENT_COUNT
    /// use the engine's own deterministic rankIdx; ELIMINATION derives a survival
    /// score (survivors by hits, then the dead by elimination tick) since rankIdx
    /// is unreliable for it.
    function _placement(Content storage c, uint8 n) internal view returns (uint8[] memory order) {
        order = new uint8[](n);
        if (c.dmHp > 0 && c.winCond != WIN_EVENT_COUNT) {
            (uint16[] memory hits, bytes memory alive, uint16[] memory outTick) =
                engine.getLastRaceDm(address(this));
            // score: survivors dominate the dead; ties broken by hits / later out.
            uint256[] memory score = new uint256[](n);
            for (uint8 i; i < n; i++) {
                score[i] = uint8(alive[i]) == 1
                    ? (uint256(2) << 32) + hits[i]
                    : (uint256(outTick[i]) << 16) + hits[i];
                order[i] = i;
            }
            // selection sort desc, stable on index (n <= 8)
            for (uint8 i; i < n; i++) {
                uint8 best = i;
                for (uint8 j = i + 1; j < n; j++) {
                    if (score[order[j]] > score[order[best]]) best = j;
                }
                if (best != i) { uint8 tmp = order[i]; order[i] = order[best]; order[best] = tmp; }
            }
            return order;
        }
        (,,,,,, bytes memory rankIdx,,) = engine.getLastRace(address(this));
        for (uint8 i; i < n; i++) order[i] = uint8(rankIdx[i]);
    }

    /// Paid places by field size (owner ruling 2026-09-06, research/
    /// l2-rules-as-data.md "RULING ADDENDUM (2026-09-06, tournament payouts)"):
    /// n>=7 -> top 3; n in 5..6 -> top 2; n in 2..4 -> top 1 (winner-take-all).
    /// Replaces the v1 top-half (ceil(n/2)) ladder.
    function _paidPlaces(uint8 n) internal pure returns (uint8) {
        if (n >= 7) return 3;
        if (n >= 5) return 2;
        return 1;
    }

    /// Pay the placement ladder from `distributable`. The number of PAID places
    /// is set by field size (_paidPlaces); within them descending linear weights
    /// over the paid places ONLY (3 places: 3/2/1; 2 places: 2/1; 1 place: all).
    /// Integer division rounds DOWN so the sum can never exceed `distributable`
    /// (dust stays unminted). For a single paid place this is winner-take-all
    /// with no dust.
    function _payLadder(Entrant[] storage es, uint8[] memory order, uint8 n, uint256 distributable)
        internal
    {
        uint8 numPaid = _paidPlaces(n);
        uint256 totalWeight = uint256(numPaid) * (uint256(numPaid) + 1) / 2;
        for (uint8 k; k < numPaid; k++) {
            uint256 weight = uint256(numPaid - k);
            uint256 amt = distributable * weight / totalWeight;
            if (amt > 0) token.mint(es[order[k]].player, amt);
        }
    }

    // ============================================================= views
    function getWager(uint256 id)
        external
        view
        returns (
            address proposer,
            address opponent,
            address acceptor,
            uint256 stake,
            Status status,
            bool tie,
            uint8 winnerIdx,
            uint64 targetBlock,
            bool revealedA,
            bool revealedB
        )
    {
        Wager storage w = wagers[id];
        return (w.proposer, w.opponent, w.acceptor, w.stake, w.status, w.tie,
                w.winnerIdx, w.targetBlock, w.revealedA, w.revealedB);
    }

    /// The tournament's frozen Content (venue preset already applied).
    function getTournamentContent(uint256 id) external view returns (Content memory) {
        return tournaments[id].content;
    }

    function getWagerContent(uint256 id) external view returns (Content memory) {
        return wagers[id].content;
    }

    function getWagerCreators(uint256 id) external view returns (address worldCreator, address trackCreator) {
        Wager storage w = wagers[id];
        return (w.worldCreator, w.trackCreator);
    }

    function getWagerCars(uint256 id)
        external
        view
        returns (uint256 carA, uint256 carB, uint256 frozenA, uint256 frozenB)
    {
        Wager storage w = wagers[id];
        return (w.carA, w.carB, frozenCarId(id, 0), frozenCarId(id, 1));
    }

    function getTournament(uint256 id)
        external
        view
        returns (
            address creator,
            uint256 stake,
            uint8 maxEntrants,
            uint8 entrants,
            Status status,
            uint64 targetBlock,
            address worldCreator,
            address trackCreator
        )
    {
        Tournament storage t = tournaments[id];
        return (t.creator, t.stake, t.maxEntrants, uint8(tourEntrants[id].length),
                t.status, t.targetBlock, t.worldCreator, t.trackCreator);
    }

    function tourEntrantCount(uint256 id) external view returns (uint256) {
        return tourEntrants[id].length;
    }

    function getTourEntrant(uint256 id, uint256 i)
        external
        view
        returns (address player, uint256 car, uint256 frozen)
    {
        Entrant storage e = tourEntrants[id][i];
        return (e.player, e.car, e.frozen);
    }
}
