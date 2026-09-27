// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {QRaceEngine} from "./QRaceEngine.sol";
import {IPetNFTView} from "./WorldCampaign.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

interface ITrackCount {
    function trackCount() external view returns (uint256);
}

/// Read surface of WorldCampaign for certified-source parents (mirror of the
/// budFromBud auth path: budInfo is keyed by the player address, so passing
/// msg.sender both authenticates the caller and locates THEIR bud).
interface IWorldCampaignView {
    function budInfo(address player, uint32 worldId, uint8 slot)
        external
        view
        returns (bool exists, bool certified, uint32 races, uint32 trials, uint256 carId);
}

/// @title GhostChallenge — the inverted-Ghost endgame: curriculum design as PvP.
/// @notice The endgame meta ruled by the owner 2026-09-04 (research/
///         evolution-tree.md "INVERTED GHOST challenges", research/
///         training-levers.md §4). In the campaign the platform hands the
///         player a world (curriculum) and they train a pet to beat its Ghost.
///         Here that is INVERTED: the platform posts a crazy boss Ghost track +
///         a trial protocol, and the competition is BUILDING THE WORLD — the
///         player assembles a curriculum (from any TrackManager tracks, typically
///         Workshop-published) and trains a fresh bud through it to fell the
///         posted Ghost. Players compete as TEACHERS, not just trainers.
///
///         Scoring is objective and on-chain (owner ruling): the leaderboard
///         records every lineage that certifies against the posted Ghost, and
///         exposes the two winners the ruling names — FIRST to fell (earliest
///         timestamp) and FEWEST total training races. The design is the bet.
///
/// This reuses the EXACT measured machinery of WorldCampaign (which is the
/// research loop that produced findings #11-#21, productized):
///   - a bud is an asexual self-branch: breedBrains(parent, parent, child,
///     seed, 15, 100) — full inheritance, 15% mutation (finding #20, lossless).
///   - training uses the measured GRR cooling arc (eps 90 -> 15 floor), per-kind
///     alpha (NN 6_250, tabular 100_000; finding #12), mask 0 (full TD youth).
///   - the trial vs the Ghost is 8 eval races at eps 4 (production nerves),
///     never mutating weights, seeds rotating per attempt; mean*10 <= bar. The
///     bar/DNF/tick budget are POSTED PER CHALLENGE (the boss can be arbitrarily
///     crazy) rather than the world defaults.
///
/// Deliberate design choices (documented, not incidental):
///   - The curriculum is LOCKED at entry and the entry is IMMUTABLE — the design
///     IS the bet, so you cannot re-tune the world after seeing others' scores.
///   - ONE entry per player per challenge, and NO rebirth. In WorldCampaign
///     delete-and-rebirth is free because SAVING is the scarce act; here the
///     TOTAL-TRAINING-RACES score must be the whole story of a lineage, so a
///     player cannot quietly restart a fresh bud to shave the race count. One
///     bud, one budget, one score.
///   - The Ghost track must NOT appear in the curriculum (the trial-is-not-a-rung
///     rule; certification must be TRANSFER to never-trained content, mirroring
///     WorldCampaign's rung/trial separation).
///   - Budding still costs 1 USDC (BUD_FEE, 6 decimals; owner ruling 2026-09-27
///     moved every q-racing fee from CDT to USDC) — budding is budding; anti-
///     spam, routed to the q-racing Treasury exactly as WorldCampaign, PocketGP
///     and Breeding do. Training and attempts stay free
///     (beyond gas): attempts are eval-only and free-by-design so the posted bar
///     must itself be grind-proof.
contract GhostChallenge {
    // --- measured constants (identical to WorldCampaign) --------------------
    uint8 public constant MUTATE_PCT = 15;
    uint256 public constant TRIAL_RACES = 8;
    uint8 public constant TRIAL_EPS = 4;
    uint32 public constant NN_ALPHA_PPM = 6_250;
    uint32 public constant TABULAR_ALPHA_PPM = 100_000;
    uint32 public constant TRAIN_CAP_PER_TX = 16;
    uint256 public constant BUD_FEE = 1e6; // 1 USDC (6 decimals)
    /// Curriculum length cap — a bloat/gas guard on the entry array. A world of
    /// more than 12 distinct rungs is not a curriculum, it's a firehose.
    uint256 public constant MAX_CURRICULUM = 12;

    // --- wiring / auth ------------------------------------------------------
    QRaceEngine public immutable engine;
    IPetNFTView public immutable petNFT;
    IWorldCampaignView public immutable campaign;
    ITrackCount public immutable tracks;
    IERC20 public immutable usdc;
    address public immutable treasury;
    address public owner;

    // --- challenges ----------------------------------------------------------
    struct Challenge {
        bool exists;
        uint256 ghostTrackId; // the boss track (never a curriculum rung)
        uint32 barX10;        // mean*10 <= this certifies
        uint16 dnf;           // DNF sentinel (must exceed the ghost's finish-step count)
        uint16 maxTicks;      // 0 = engine default
        uint64 deadline;      // no training/attempts after this timestamp
    }

    // --- entries (a player's lineage in a challenge) -------------------------
    struct Entry {
        bool exists;
        bool felled;      // certified against the posted Ghost — locked forever
        uint32 races;     // lifetime training races = THE SCORE
        uint32 attempts;  // Ghost attempts (rotates eval seeds per attempt)
        uint32 walk;      // per-entry training seed base
        uint32 fellRaces; // races at the moment of felling (the recorded score)
        uint64 fellAt;    // timestamp of felling (first-to-fell ordering)
        uint256[] curriculum; // locked at entry — the design, the bet
    }

    uint256 public challengeCount;
    mapping(uint256 => Challenge) internal challenges;
    // challengeId => player => entry
    mapping(uint256 => mapping(address => Entry)) internal entries;
    // challengeId => finishers, appended in fell order (timestamps non-decreasing)
    mapping(uint256 => address[]) internal finishers;

    error NotOwner();
    error BadChallenge();
    error GhostTrackMissing();
    error DeadlineInPast();
    error DeadlinePassed();
    error BadCurriculum();      // empty or over the cap
    error GhostInCurriculum();  // the trial-is-not-a-rung rule
    error AlreadyEntered();     // one entry per player per challenge
    error NoEntry();
    error NotYourPet();
    error NoBud();
    error SourceNotCertified();
    error AlreadyFelled();      // a felled lineage is done — no re-train, no re-attempt
    error BadTrack();           // curriculum index out of range
    error TooManyRaces();
    error NoFinishers();

    event ChallengePosted(
        uint256 indexed challengeId, uint256 ghostTrackId, uint32 barX10, uint16 dnf, uint16 maxTicks, uint64 deadline
    );
    event Entered(uint256 indexed challengeId, address indexed player, uint256 carId, uint256 parentCarId, uint256 rungs);
    event TrainedEntry(uint256 indexed challengeId, address indexed player, uint256 track, uint32 n, uint32 lifetime);
    event GhostAttempt(uint256 indexed challengeId, address indexed player, uint32 meanX10, bool felled);
    event GhostFelled(uint256 indexed challengeId, address indexed player, uint32 totalTrainingRaces, uint256 timestamp);

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(
        QRaceEngine _engine,
        IPetNFTView _petNFT,
        IWorldCampaignView _campaign,
        ITrackCount _tracks,
        IERC20 _usdc,
        address _treasury
    ) {
        engine = _engine;
        petNFT = _petNFT;
        campaign = _campaign;
        tracks = _tracks;
        usdc = _usdc;
        treasury = _treasury;
        owner = msg.sender;
    }

    // ------------------------------------------------------------- post
    /// The platform posts a boss Ghost track and its trial protocol + deadline.
    /// The ghost track must already exist in TrackManager (ids are the dense
    /// [0, trackCount) range that addTrack assigns). Challenges are concurrent
    /// and independent — each gets its own id.
    function postChallenge(uint256 ghostTrackId, uint32 barX10, uint16 dnf, uint16 maxTicks, uint64 deadline)
        external
        onlyOwner
        returns (uint256 challengeId)
    {
        if (ghostTrackId >= tracks.trackCount()) revert GhostTrackMissing();
        if (barX10 == 0 || dnf == 0) revert BadChallenge();
        if (deadline <= block.timestamp) revert DeadlineInPast();
        challengeId = challengeCount++;
        challenges[challengeId] = Challenge({
            exists: true,
            ghostTrackId: ghostTrackId,
            barX10: barX10,
            dnf: dnf,
            maxTicks: maxTicks,
            deadline: deadline
        });
        emit ChallengePosted(challengeId, ghostTrackId, barX10, dnf, maxTicks, deadline);
    }

    // ------------------------------------------------------------- enter
    /// Register YOUR curriculum and mint the challenge-scoped bud. The parent is
    /// either an owned PetNFT pet (`fromBud == false`, `petId`) or one of YOUR
    /// certified WorldCampaign buds (`fromBud == true`, `srcWorldId`/`srcSlot`) —
    /// mirroring WorldCampaign.budFromPet / budFromBud auth. The curriculum is
    /// ANY TrackManager tracks (typically Workshop-published); it is capped, must
    /// be non-empty, and must NOT contain the Ghost track. Once created the entry
    /// is IMMUTABLE and there is exactly one per player per challenge.
    function enterChallenge(
        uint256 challengeId,
        uint256[] calldata curriculumTracks,
        bool fromBud,
        uint256 petId,
        uint32 srcWorldId,
        uint8 srcSlot,
        uint32 seed
    ) external returns (uint256 carId) {
        Challenge storage c = challenges[challengeId];
        if (!c.exists) revert BadChallenge();
        if (block.timestamp > c.deadline) revert DeadlinePassed();

        Entry storage e = entries[challengeId][msg.sender];
        if (e.exists) revert AlreadyEntered();

        uint256 len = curriculumTracks.length;
        if (len == 0 || len > MAX_CURRICULUM) revert BadCurriculum();
        for (uint256 i; i < len; i++) {
            if (curriculumTracks[i] == c.ghostTrackId) revert GhostInCurriculum();
        }

        // Resolve + authenticate the parent (mirror of the two WorldCampaign
        // budding paths). Auth runs BEFORE the fee so a bad parent never depends
        // on the caller's USDC allowance.
        uint256 parentCarId;
        if (fromBud) {
            (bool srcExists, bool certified,,, uint256 srcCarId) = campaign.budInfo(msg.sender, srcWorldId, srcSlot);
            if (!srcExists) revert NoBud();
            if (!certified) revert SourceNotCertified(); // evolution flows through Trials
            parentCarId = srcCarId;
        } else {
            if (petNFT.ownerOf(petId) != msg.sender) revert NotYourPet();
            parentCarId = petId;
        }

        // Every budding costs 1 USDC (BUD_FEE) — collected here, exactly as
        // WorldCampaign._bud. USDC is a plain ERC20 (no fee-on-transfer) so a
        // straight transferFrom to the Treasury is safe.
        require(usdc.transferFrom(msg.sender, treasury, BUD_FEE), "usdc");

        carId = entryCarId(challengeId, msg.sender);
        uint8 kind = engine.brainKind(parentCarId);
        engine.setBrainKind(carId, kind, seed);
        engine.breedBrains(parentCarId, parentCarId, carId, seed, MUTATE_PCT, 100);

        e.exists = true;
        e.walk = seed;
        e.curriculum = curriculumTracks;
        emit Entered(challengeId, msg.sender, carId, parentCarId, len);
    }

    // ------------------------------------------------------------- train
    /// Raise the entry bud on one of the ENTRANT'S OWN curriculum tracks — the
    /// curriculum lever (research/training-levers.md), identical config to
    /// WorldCampaign.train: cooled epsilon from the lifetime race counter,
    /// per-kind alpha, world-channel senses for NN kinds, full-TD mask 0. Every
    /// race increments the score. No training after the deadline, and none once
    /// the lineage has felled the Ghost (the score is then locked).
    function trainEntry(uint256 challengeId, uint256 trackIdx, uint32 n) external {
        if (n == 0 || n > TRAIN_CAP_PER_TX) revert TooManyRaces();
        Challenge storage c = challenges[challengeId];
        if (!c.exists) revert BadChallenge();
        if (block.timestamp > c.deadline) revert DeadlinePassed();
        Entry storage e = entries[challengeId][msg.sender];
        if (!e.exists) revert NoEntry();
        if (e.felled) revert AlreadyFelled();
        if (trackIdx >= e.curriculum.length) revert BadTrack();
        uint256 trk = e.curriculum[trackIdx];

        uint256 id = entryCarId(challengeId, msg.sender);
        uint8 kind = engine.brainKind(id);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 s; s < n; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            // GRR cooling: drop = races*8/10, floor 15 (the measured arc)
            uint256 drop = uint256(e.races + s) * 8 / 10;
            cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.alphaPpm = kind == 0 ? TABULAR_ALPHA_PPM : NN_ALPHA_PPM;
            cfg.nnExtInputs = kind != 0;
            unchecked {
                cfg.seed = e.walk + (e.races + s) * 137;
            }
            engine.runRace(msg.sender, ids, trk, cfg);
        }
        e.races += n;
        emit TrainedEntry(challengeId, msg.sender, trk, n, e.races);
    }

    // ------------------------------------------------------------- attempt
    /// The trial protocol vs the posted Ghost: TRIAL_RACES eval races at eps 4
    /// (weights untouched) on the boss track, seeds rotating per attempt. If
    /// mean*10 <= the posted bar the lineage FELLS the Ghost — its score (total
    /// training races) and timestamp are recorded on the leaderboard forever.
    /// Attempts are free (eval only); a felled lineage cannot attempt again.
    function attemptGhost(uint256 challengeId) external returns (uint32 meanX10, bool felled) {
        Challenge storage c = challenges[challengeId];
        if (!c.exists) revert BadChallenge();
        if (block.timestamp > c.deadline) revert DeadlinePassed();
        Entry storage e = entries[challengeId][msg.sender];
        if (!e.exists) revert NoEntry();
        if (e.felled) revert AlreadyFelled();

        uint256 id = entryCarId(challengeId, msg.sender);
        uint8 kind = engine.brainKind(id);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        uint32 total;
        uint32 seedBase;
        unchecked {
            seedBase = uint32(uint256(keccak256(abi.encodePacked("GC.trial", msg.sender, challengeId, e.attempts))));
        }
        for (uint256 r; r < TRIAL_RACES; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](1);
            cfg.raceEps[0] = TRIAL_EPS;
            cfg.maxTicks = c.maxTicks;
            cfg.nnExtInputs = kind != 0;
            unchecked {
                cfg.seed = seedBase + uint32(r * 977);
            }
            (, bool fin, uint16 steps) = engine.runRace(msg.sender, ids, c.ghostTrackId, cfg);
            total += fin ? steps : c.dnf;
        }
        meanX10 = total * 10 / uint32(TRIAL_RACES);
        e.attempts++;
        felled = meanX10 <= c.barX10;
        if (felled) {
            e.felled = true;
            e.fellRaces = e.races;
            e.fellAt = uint64(block.timestamp);
            finishers[challengeId].push(msg.sender);
            emit GhostFelled(challengeId, msg.sender, e.races, block.timestamp);
        }
        emit GhostAttempt(challengeId, msg.sender, meanX10, felled);
    }

    // ------------------------------------------------------------- views
    /// Synthetic engine carId for an entry bud: keccak-derived, disjoint by
    /// construction (2^-224) from PetNFT token ids, the GHOST_BASE family, tier
    /// rival ids, AND WorldCampaign's "WC.bud" namespace — the engine brain
    /// space is one global namespace shared by every caller contract.
    function entryCarId(uint256 challengeId, address player) public pure returns (uint256) {
        return uint256(keccak256(abi.encodePacked("GC.bud", challengeId, player)));
    }

    function challengeInfo(uint256 challengeId)
        external
        view
        returns (bool exists, uint256 ghostTrackId, uint32 barX10, uint16 dnf, uint16 maxTicks, uint64 deadline)
    {
        Challenge storage c = challenges[challengeId];
        return (c.exists, c.ghostTrackId, c.barX10, c.dnf, c.maxTicks, c.deadline);
    }

    function entryInfo(uint256 challengeId, address player)
        external
        view
        returns (bool exists, bool felled, uint32 races, uint32 attempts, uint32 fellRaces, uint64 fellAt, uint256 carId)
    {
        Entry storage e = entries[challengeId][player];
        return (e.exists, e.felled, e.races, e.attempts, e.fellRaces, e.fellAt, entryCarId(challengeId, player));
    }

    /// The entrant's locked curriculum (the design of record).
    function entryCurriculum(uint256 challengeId, address player) external view returns (uint256[] memory) {
        return entries[challengeId][player].curriculum;
    }

    /// Every lineage that has felled the posted Ghost, in fell order.
    function finisherList(uint256 challengeId) external view returns (address[] memory) {
        return finishers[challengeId];
    }

    function finisherCount(uint256 challengeId) external view returns (uint256) {
        return finishers[challengeId].length;
    }

    /// Leaderboard winner #1 (owner ruling): the FIRST lineage to certify.
    /// Finishers are appended on felling and block timestamps are non-decreasing,
    /// so the earliest fellAt is the first appended (index 0). Ties within a block
    /// break to the earlier transaction, which is also the earlier append.
    function firstToFell(uint256 challengeId)
        external
        view
        returns (address player, uint32 totalTrainingRaces, uint64 timestamp)
    {
        address[] storage fs = finishers[challengeId];
        if (fs.length == 0) revert NoFinishers();
        player = fs[0];
        Entry storage e = entries[challengeId][player];
        return (player, e.fellRaces, e.fellAt);
    }

    /// Leaderboard winner #2 (owner ruling): FEWEST total training races. Ties
    /// break to the earlier finisher (the first to reach that race count).
    function fewestRaces(uint256 challengeId)
        external
        view
        returns (address player, uint32 totalTrainingRaces, uint64 timestamp)
    {
        address[] storage fs = finishers[challengeId];
        uint256 nfin = fs.length;
        if (nfin == 0) revert NoFinishers();
        player = fs[0];
        uint32 best = entries[challengeId][player].fellRaces;
        uint64 bestAt = entries[challengeId][player].fellAt;
        for (uint256 i = 1; i < nfin; i++) {
            Entry storage e = entries[challengeId][fs[i]];
            if (e.fellRaces < best) {
                best = e.fellRaces;
                bestAt = e.fellAt;
                player = fs[i];
            }
        }
        return (player, best, bestAt);
    }
}
