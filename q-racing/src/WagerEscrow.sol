// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {QRaceEngine} from "./QRaceEngine.sol";
import {TrackManager} from "./TrackManager.sol";
import {Bytes} from "./Bytes.sol";
import {IFieldGate} from "./FieldGate.sol";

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

/// The world's pinned rules-module version (WorldRegistry.worldRules).
interface IWorldRulesView {
    function worldRules(uint32 worldId) external view returns (uint16);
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
///      (mirror Wagers.settle; WorldLoops' daily ghost wager instead FORFEITS an
///      aged-out target, research/wager-house-edge.md).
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
///      seed once it is known. So the moment a party FIELDS a brain (propose /
///      accept / entry) it is SNAPSHOTTED into a frozen clone carId
///      (breedBrains(car,car,clone,seed,0,100) — the exact-copy idiom,
///      WorldLoops.sol:288) and the CLONE races at settle. The clone is a
///      distinct carId no one trains, so once the seed is public the raced brain
///      can no longer be ground. Every freeze precedes the seed block (fixed at
///      accept / start), so the seed is unknowable to both parties when their
///      brains freeze. The tournament uses the same freeze; its bracket matches
///      are seeded by each round's future blockhash (nobody can steer them), so
///      per-entrant secrets add no security there and are deliberately omitted.
///   4. FIELDING AUTHORITY (audit fix 2026-10-03, src/FieldGate.sol): the
///      `field` argument of propose / accept / enterTournament is a FieldGate
///      ref — the caller's own HEALTHY PetNFT pet, or one of the caller's own
///      WorldCampaign / CommunityCampaign buds — resolved against msg.sender
///      at the freeze (_freeze); a refused ref reverts the whole call.
///      Founder lines, ghosts, scripted cars, retired studs and other
///      wallets' brains are refused. The proposer is frozen AT PROPOSE (it
///      was fielded then; a later retirement, sale or re-train of the source
///      cannot reach the pot).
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
///         rake); a TIED bracket match is decided by a best-of-3 duel of the
///         two frozen clones (owner ruling 2026-09-28; see settleMatch). The
///         exact clone copies the entry car's DUEL brains too (BrainStore
///         breedBrains / _inheritDuel, owner ruling 2026-09-28), so the
///         tie-break reflects the entrant's trained duel skill.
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
    uint8 public constant MAX_ENTRANTS = 8;        // bracket size cap (8 -> 7 matches + 3rd place)
    uint8 public constant TIER_TAG = 210;          // UI marker for escrow races

    // win-condition selectors, mirrored from QRaceEngine (buildMode, :635-637)
    uint8 internal constant WIN_FINISH_ORDER = 0;
    uint8 internal constant WIN_EVENT_COUNT = 2;

    // --- wiring / auth ------------------------------------------------------
    QRaceEngine public immutable engine;
    Bytes public immutable token;
    IWorkshopPublisher public immutable workshop;
    IWorldRegistryView public immutable registry;
    /// Who may field which brain (src/FieldGate.sol). Immutable: no one can
    /// widen fielding after deploy.
    IFieldGate public immutable gate;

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

    // --- bracket settlement + refund timeline + cranker tips -----------------
    /// tournament id => timestamp after which an UNSETTLED tournament (Open or a
    /// bracket in progress) may be refunded by anyone (refundTournament).
    mapping(uint256 => uint64) public tourRefundAt;
    uint64 public constant DEFAULT_REFUND_AFTER = 7 days;
    uint64 public constant MIN_REFUND_AFTER = 1 days;
    uint64 public constant MAX_REFUND_AFTER = 90 days;
    /// CRANKER TIP (owner ruling 2026-09-28): whoever settles a bracket match
    /// (or refunds a stalled tournament) is paid pot * tipBps / 10_000 from the
    /// pot. Creator-set at creation; the code cap bounds the WHOLE bracket:
    /// tipBps * maxMatches(maxEntrants) <= MAX_TIP_TOTAL_BPS (2%). Default
    /// 0.25%/match (8 entrants: 7 matches + the 3rd-place match = 2%).
    uint16 public constant DEFAULT_TIP_BPS = 25;
    uint16 public constant MAX_TIP_TOTAL_BPS = 200;
    /// One bracket match (entrant indexes; `third` = the 3rd-place match).
    struct Match {
        uint8 a;
        uint8 b;
        uint8 winner;
        bool done;
        bool third;
    }
    /// tournament id => the CURRENT round's matches
    mapping(uint256 => Match[]) internal tourMatches;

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
    enum Status { None, Open, Locked, Settled, Void }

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
        uint16 rules;         // the content world's pinned rules version (1 = none)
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
        uint16 rules;          // the content world's pinned rules version (1 = none)
        // single-elimination bracket (Locked = in progress)
        uint16 tipBps;         // cranker tip per settled match (bps of the pot)
        uint8 round;           // 1-based
        uint8 matchesLeft;     // unsettled matches this round
        uint8 bye;             // entrant idx + 1 advancing without a match this round (0 = none)
        uint8 semiA;           // semifinal losers + 1 (the 3rd-place match), 0 = none
        uint8 semiB;
        uint256 tipsPaid;
        uint8[3] places;       // final placement: champion, runner-up, 3rd (valid once Settled)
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
    error BadTip();
    error MatchDone();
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
    event RoundScheduled(uint256 indexed id, uint8 round, uint8 matches, uint64 targetBlock);
    event MatchSettled(uint256 indexed id, uint8 round, uint8 matchIdx, uint8 winner, uint8 loser, address cranker, uint256 tip);
    event TourRefunded(uint256 indexed id);

    constructor(
        QRaceEngine _engine,
        Bytes _token,
        IWorkshopPublisher _workshop,
        IWorldRegistryView _registry,
        IFieldGate _gate
    ) {
        engine = _engine;
        token = _token;
        workshop = _workshop;
        registry = _registry;
        gate = _gate;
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
    /// PROPOSE a wager fielding `field` (a FieldGate ref: the caller's own
    /// healthy pet or own bud). Burns the proposer's stake into escrow, commits
    /// the exact content/mode (immutable once accepted), snapshots the raked
    /// creators, FREEZES the proposer's brain into its clone, and fixes the
    /// proposer's seed-secret commitment. Does NOT race. `opponent`==0 opens the
    /// wager to anyone; otherwise only that address may accept.
    function propose(Content calldata c, uint256 stake, address opponent, uint256 field, bytes32 commit)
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
        w.openedAt = uint64(block.number);
        w.status = Status.Open;
        w.commitA = commit;
        (w.worldCreator, w.trackCreator) = _resolveCreators(c.worldId, c.trackId);
        w.rules = _rulesOf(c.worldId);
        w.content = c;
        _applyVenue(w.content);
        // Freeze the proposer's brain now (fielded = frozen). The seed block is
        // fixed only at accept, so it is unknowable here.
        w.carA = _freeze(field, frozenCarId(id, 0), commit, w.rules);

        emit Proposed(id, msg.sender, opponent, stake, c.trackId, c.worldId);
    }

    /// ACCEPT an open wager fielding `field` (a FieldGate ref, as propose).
    /// Burns the matching stake, freezes the acceptor's brain into its clone
    /// (the load-bearing freeze; the proposer's froze at propose), fixes a
    /// future seed block, and locks in the acceptor's seed-secret commitment.
    /// Does NOT race.
    function accept(uint256 id, uint256 field, bytes32 commit) external nonReentrant {
        Wager storage w = wagers[id];
        if (w.status != Status.Open) revert BadState();
        if (msg.sender == w.proposer) revert SelfPlay();
        if (w.opponent != address(0) && msg.sender != w.opponent) revert NotInvited();

        token.burn(msg.sender, w.stake);
        w.acceptor = msg.sender;
        w.commitB = commit;
        w.targetBlock = uint64(block.number) + SETTLE_DELAY;
        w.status = Status.Locked;

        // The seed block is not yet mined, so freezing here fixes what races
        // before the seed can be known.
        uint256 fB = frozenCarId(id, 1);
        w.carB = _freeze(field, fB, commit, w.rules);

        emit Accepted(id, msg.sender, w.targetBlock, frozenCarId(id, 0), fB);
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
    /// Open an N-entrant (2..8) wagered tournament: a SINGLE-ELIMINATION
    /// BRACKET of 1v1 head-to-head races up to a final (owner ruling
    /// 2026-09-28; the old single N-car race is gone — 8-car races stay only as
    /// a gas benchmark). `stake` is the per-entry cost; the pot is the sum of
    /// entries. Paid places by field size: n>=7 top 3 (a 3rd-place match
    /// between the semifinal losers), n 5..6 top 2, n 2..4 winner-take-all.
    /// Creatorless-aware rake is snapshotted here. Default refund window and
    /// cranker tip (DEFAULT_REFUND_AFTER / DEFAULT_TIP_BPS).
    function createTournament(Content calldata c, uint256 stake, uint8 maxEntrants)
        external
        returns (uint256 id)
    {
        return _createTournament(c, stake, maxEntrants, DEFAULT_REFUND_AFTER, DEFAULT_TIP_BPS);
    }

    /// As createTournament, with a creator-chosen refund window AND cranker tip
    /// (bps of the pot per settled match; tipBps * maxMatches <= 2%).
    function createTournament(Content calldata c, uint256 stake, uint8 maxEntrants, uint64 refundAfter, uint16 tipBps)
        external
        returns (uint256 id)
    {
        return _createTournament(c, stake, maxEntrants, refundAfter, tipBps);
    }

    /// As createTournament, with the creator-chosen REFUND TIMELINE: if the
    /// tournament is not settled within `refundAfter` seconds of creation,
    /// anyone may refund every stake (refundTournament). Bounded [1d, 90d].
    function createTournament(Content calldata c, uint256 stake, uint8 maxEntrants, uint64 refundAfter)
        external
        returns (uint256 id)
    {
        return _createTournament(c, stake, maxEntrants, refundAfter, DEFAULT_TIP_BPS);
    }

    function _createTournament(Content calldata c, uint256 stake, uint8 maxEntrants, uint64 refundAfter, uint16 tipBps)
        internal
        returns (uint256 id)
    {
        if (refundAfter < MIN_REFUND_AFTER || refundAfter > MAX_REFUND_AFTER) revert BadRefundWindow();
        if (stake < MIN_STAKE) revert BadStake();
        if (maxEntrants < MIN_ENTRANTS || maxEntrants > MAX_ENTRANTS) revert TourFull();
        if (uint256(tipBps) * maxMatches(maxEntrants) > MAX_TIP_TOTAL_BPS) revert BadTip();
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
        t.rules = _rulesOf(c.worldId);
        t.tipBps = tipBps;
        t.content = c;
        _applyVenue(t.content);
        tourRefundAt[id] = uint64(block.timestamp) + refundAfter;

        emit TourCreated(id, msg.sender, stake, maxEntrants, c.trackId, c.worldId);
    }

    /// Enter a tournament fielding `field` (a FieldGate ref: the caller's own
    /// healthy pet or own bud). Burns the entry stake into the pot and freezes
    /// the brain into a per-entry clone (the same freeze invariant). One entry
    /// per wallet.
    function enterTournament(uint256 id, uint256 field, bytes32 commit) external nonReentrant {
        Tournament storage t = tournaments[id];
        if (t.status != Status.Open) revert BadState();
        Entrant[] storage es = tourEntrants[id];
        if (es.length >= t.maxEntrants) revert TourFull();
        if (tourEntered[id][msg.sender]) revert AlreadyEntered();

        token.burn(msg.sender, t.stake);
        tourEntered[id][msg.sender] = true;

        uint256 frozen = frozenTourCarId(id, es.length);
        uint256 car = _freeze(field, frozen, keccak256(abi.encodePacked(commit, id, es.length)), t.rules);
        es.push(Entrant({player: msg.sender, car: car, frozen: frozen, commit: commit}));

        emit TourEntered(id, msg.sender, car, frozen);
    }

    /// Lock the field and schedule round 1 (seeded by a future block). The
    /// creator starts once at least MIN_ENTRANTS have entered.
    function startTournament(uint256 id) external {
        Tournament storage t = tournaments[id];
        if (t.status != Status.Open) revert BadState();
        if (msg.sender != t.creator) revert NotAParty();
        uint8 n = uint8(tourEntrants[id].length);
        if (n < MIN_ENTRANTS) revert TourNotEnough();
        t.status = Status.Locked;
        uint8[] memory alive = new uint8[](n);
        for (uint8 i; i < n; i++) alive[i] = i;
        _schedule(id, t, alive);
        emit TourStarted(id, n, t.targetBlock);
    }

    /// Bracket matches a field of `n` plays (n-1 eliminations + the 3rd-place
    /// match for n >= 7) — what the tip cap is measured against.
    function maxMatches(uint8 n) public pure returns (uint256) {
        return uint256(n) - 1 + (n >= 7 ? 1 : 0);
    }

    /// Pair the round's field in order (the Tournament.sol bye rule: an odd
    /// entrant out gets a BYE and leads the next round). A 2-entrant round is
    /// the FINAL; for n >= 7 the two semifinal losers play the 3rd-place match
    /// alongside it. Every match of a round is seeded by the SAME future block.
    function _schedule(uint256 id, Tournament storage t, uint8[] memory alive) internal {
        t.round++;
        delete tourMatches[id];
        Match[] storage ms = tourMatches[id];
        uint256 k = alive.length;
        uint256 i;
        for (; i + 1 < k; i += 2) ms.push(Match({a: alive[i], b: alive[i + 1], winner: 0, done: false, third: false}));
        t.bye = i < k ? alive[i] + 1 : 0;
        if (k == 2 && t.semiA != 0) {
            ms.push(Match({a: t.semiA - 1, b: t.semiB - 1, winner: 0, done: false, third: true}));
        }
        t.matchesLeft = uint8(ms.length);
        t.targetBlock = uint64(block.number) + SETTLE_DELAY;
        emit RoundScheduled(id, t.round, uint8(ms.length), t.targetBlock);
    }

    /// SETTLE one bracket match (PERMISSIONLESS): the two frozen clones race
    /// 1v1 on the content (the 1v1 wager race; a tie is broken by a best-of-3
    /// duel of the two frozen clones — see the TIE-BREAK note in the body),
    /// seeded by the round's future blockhash + the match index — fully fixed
    /// before anyone could know it, so who settles and in what order cannot
    /// change any outcome. Re-arms the round if its seed block aged out of the
    /// 256-block window. The settler earns the cranker tip. When the round's
    /// last match settles, winners advance (bye first); after the final the
    /// ladder is paid. CEI + reentrancy-guarded.
    function settleMatch(uint256 id, uint8 k) external nonReentrant {
        Tournament storage t = tournaments[id];
        if (t.status != Status.Locked) revert BadState();
        Match storage m = tourMatches[id][k];
        if (m.done) revert MatchDone();
        if (block.number <= t.targetBlock) revert SeedNotReady();
        bytes32 bh = blockhash(t.targetBlock);
        if (bh == bytes32(0)) {
            t.targetBlock = uint64(block.number) + SETTLE_DELAY;
            emit TourRearmed(id, t.targetBlock);
            return;
        }
        uint256 seed = uint256(keccak256(abi.encodePacked(bh, id, t.round, k)));
        Entrant[] storage es = tourEntrants[id];
        (uint8 widx, bool tie) = _race2ids(es[m.a].frozen, es[m.b].frozen, t.content, t.rules, uint32(seed));
        // TIE-BREAK (owner ruling 2026-09-28): a best-of-3 DUEL between the two
        // frozen clones' duel brains in the content's duel game (engine
        // duelOnce, bo3 on: first to 2 decisive RPS rounds / Lane Blotto's own
        // first-to-3; drawn rounds re-throw; cap -> seeded coin), seeded from
        // the same committed match seed, noLearnMask 3 (neither clone learns).
        if (tie) {
            widx = engine.duelOnce(es[m.a].frozen, es[m.b].frozen, uint32(seed >> 32), t.content.duelGame, true, 0, 0, 3, 0, 0)
                ? 0
                : 1;
        }
        m.winner = widx == 0 ? m.a : m.b;
        m.done = true;
        t.matchesLeft--;
        uint256 tip = t.stake * es.length * t.tipBps / 10_000;
        t.tipsPaid += tip;
        emit MatchSettled(id, t.round, k, m.winner, widx == 0 ? m.b : m.a, msg.sender, tip);
        if (t.matchesLeft == 0) _advance(id, t, es);
        if (tip != 0) token.mint(msg.sender, tip);
    }

    function _advance(uint256 id, Tournament storage t, Entrant[] storage es) internal {
        Match[] storage ms = tourMatches[id];
        uint256 w = ms.length;
        bool hasThird = ms[w - 1].third;
        if (hasThird) w--;
        if (w == 1 && t.bye == 0) {
            // the FINAL (2 in play) — and the 3rd-place match beside it
            Match storage f = ms[0];
            t.places[0] = f.winner;
            t.places[1] = f.winner == f.a ? f.b : f.a;
            if (hasThird) t.places[2] = ms[1].winner;
            _payTournament(id, t, es);
            return;
        }
        uint8[] memory next = new uint8[](w + (t.bye != 0 ? 1 : 0));
        uint256 j;
        if (t.bye != 0) next[j++] = t.bye - 1;
        for (uint256 i; i < w; i++) next[j++] = ms[i].winner;
        // the round with exactly 4 in play (two matches, no bye) is the
        // semifinal: its losers meet for 3rd place when 3 places are paid
        if (w == 2 && t.bye == 0 && es.length >= 7) {
            t.semiA = (ms[0].winner == ms[0].a ? ms[0].b : ms[0].a) + 1;
            t.semiB = (ms[1].winner == ms[1].a ? ms[1].b : ms[1].a) + 1;
        }
        _schedule(id, t, next);
    }

    function _payTournament(uint256 id, Tournament storage t, Entrant[] storage es) internal {
        // CEI: flip terminal state before any mint.
        t.status = Status.Settled;
        uint8 n = uint8(es.length);
        uint256 pot = t.stake * uint256(n);
        uint256 rake = _payRake(t.worldCreator, t.trackCreator, pot);
        uint8 paid = _paidPlaces(n);
        uint8[] memory order = new uint8[](paid);
        for (uint8 k; k < paid; k++) order[k] = t.places[k];
        _payLadder(es, order, n, pot - rake - t.tipsPaid);
        emit TourSettled(id, n, pot, rake);
    }

    /// REFUND TIMELINE: once `tourRefundAt` passes, anyone may void an
    /// UNSETTLED tournament (Open, or a bracket in progress) and refund every
    /// entrant an equal share of what is left of the pot (no rake; tips already
    /// paid to match settlers stay paid). The refunder earns one cranker tip.
    /// A settled/void tournament is final.
    function refundTournament(uint256 id) external nonReentrant {
        Tournament storage t = tournaments[id];
        if (t.status != Status.Open && t.status != Status.Locked) revert BadState();
        if (block.timestamp < tourRefundAt[id]) revert NotRefundable();
        Entrant[] storage es = tourEntrants[id];
        uint256 pot = t.stake * es.length;
        uint256 tip = pot * t.tipBps / 10_000;
        t.tipsPaid += tip;
        t.status = Status.Void;
        uint256 each = es.length == 0 ? 0 : (pot - t.tipsPaid) / es.length;
        for (uint256 i; i < es.length; i++) if (each != 0) token.mint(es[i].player, each);
        if (tip != 0) token.mint(msg.sender, tip);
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

    /// FIELD + FREEZE: resolve the caller's `field` ref through the FieldGate
    /// (reverts for anything the caller does not own / may not field — the
    /// whole call, burn included, unwinds), then exact-copy clone the resolved
    /// brain (mutatePct=0, inheritPct=100) — WorldLoops.sol:287-288. RULES PIN:
    /// the (fresh, per-pot) clone is first bound to the content world's rules
    /// version `v` (no-op for v1), so the race runs that version and the clone
    /// is the only brain it could ever write. Returns the fielded carId.
    function _freeze(uint256 field, uint256 dst, bytes32 salt, uint16 v) internal returns (uint256 src) {
        src = gate.resolve(msg.sender, field);
        if (v > 1) engine.bindRules(dst, v);
        uint8 kind = engine.brainKind(src);
        uint32 cloneSeed = uint32(uint256(salt));
        engine.setBrainKind(dst, kind, cloneSeed);
        engine.breedBrains(src, src, dst, cloneSeed, 0, 100);
    }

    /// The content world's pinned rules version (1 for no world / unpinned).
    function _rulesOf(uint32 worldId) internal view returns (uint16 v) {
        if (worldId != 0) v = IWorldRulesView(address(registry)).worldRules(worldId);
        if (v == 0) v = 1;
    }

    /// run a pot race under the content world's rules version
    function _run(uint16 v, uint256[] memory ids, uint256 trackId, QRaceEngine.RaceCfg memory cfg)
        internal
        returns (uint8 rank)
    {
        (rank,,) = v <= 1
            ? engine.runRace(address(this), ids, trackId, cfg)
            : engine.runRaceRules(address(this), ids, trackId, cfg, v);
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
        return _race2ids(frozenCarId(id, 0), frozenCarId(id, 1), w.content, w.rules, seed);
    }

    /// The 1v1 race of two frozen clones under the content's pinned rules
    /// version — the 1v1 wager race, reused for every bracket match.
    function _race2ids(uint256 fA, uint256 fB, Content storage c, uint16 rules, uint32 seed)
        internal
        returns (uint8, bool)
    {
        uint256[] memory ids = new uint256[](2);
        ids[0] = fA;
        ids[1] = fB;
        bool anyNN = engine.brainKind(fA) != 0 || engine.brainKind(fB) != 0;
        QRaceEngine.RaceCfg memory cfg = _buildCfg(c, 2, seed, anyNN);
        uint8 rank = _run(rules, ids, c.trackId, cfg);
        return _winner2(c, rank);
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

    /// Bracket progress: current round, unsettled matches in it, the round's
    /// bye (entrant idx + 1, 0 = none), the tip terms and tips paid so far, and
    /// the final placement (champion, runner-up, 3rd — valid once Settled).
    function getBracket(uint256 id)
        external
        view
        returns (uint8 round, uint8 matchesLeft, uint8 bye, uint16 tipBps, uint256 tipsPaid, uint8[3] memory places)
    {
        Tournament storage t = tournaments[id];
        return (t.round, t.matchesLeft, t.bye, t.tipBps, t.tipsPaid, t.places);
    }

    /// The current round's matches (entrant indexes; `third` = 3rd-place match).
    function getMatches(uint256 id) external view returns (Match[] memory) {
        return tourMatches[id];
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
