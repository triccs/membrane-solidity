// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {QRaceEngine} from "./QRaceEngine.sol";
import {WorldCampaign} from "./WorldCampaign.sol";
import {CampaignLib} from "./CampaignLib.sol";

/// @title MirrorChapter — the M5 "Signs & mirrors" quality-gated rung
/// @notice A CHAPTER within the movement arc (owner ruling 2026-09-05,
///         research/movement-curriculum.md rung M5). M5 is the CONCEPT rung:
///         reading the WORLD'S language — a realm-channel SIGNPOST that marks
///         the correct corridor while the junctions themselves are flag-
///         aliased. Finding #26 measured that mere POOL MEMBERSHIP does NOT
///         teach sign-reading (an all-finish gate is blind-passable: the
///         wrong-side detour still finishes). The protocol that DOES work is
///         finding #14's FLASH CARDS: ALTERNATING TRUE MIRRORS under a QUALITY
///         gate (both mirrors <= a time bar), re-imprinting non-readers.
///
///         This contract is a caller-registered TRAINER, exactly like
///         WorldCampaign: it must be an engine caller (engine.setCaller) and it
///         trains the SAME bud brain WorldCampaign raises (same budCarId). It
///         never mints or owns a bud — it reads the player's bud through
///         WorldCampaign.budInfo (auth: only msg.sender's bud is ever touched,
///         because budCarId keys on the caller) and drives extra flash-card
///         training + a held-out mirror-pair exam on top of the base campaign.
///
///         PLASTICITY INTERPLAY (the load-bearing rule): a chapter trains a bud
///         the same way wc.train does — YOUTH ONLY. Every post-certification TD
///         regime destroys the certified property (finding #19, seven regimes),
///         so trainChapter reverts on a CERTIFIED bud, mirroring
///         WorldCampaign's own guard. The chapter sits BEFORE the Ghost/Trial:
///         mask 0 (full TD), nnExtInputs on, cooled epsilon.
///
///         MEASURED protocol (Gate3FinalSim.t.sol test_g3mirror_probe /
///         nnAttempt, finding #14; CurriculumM5Sim finding #26), mirrored here:
///           - flash cards ALTERNATE the two true mirrors in BLOCKS OF 8 races
///             (Gate3 trainMirror: k % 16 < 8 ? L : R) — the channel is the
///             only cross-member predictor of the correct side;
///           - the epsilon arc CONTINUES the bud's youth arc (Gate3 runs the
///             flash cards right after the rookie rung at the same race index
///             r): arc index = the bud's WorldCampaign training races + its
///             chapter races, GRR cooling drop = idx*8/10, floor 15;
///           - QUALITY gate: BOTH mirrors' 8-race eps-4 mean*10 <= bar, with
///             the measured bar 115 on the 1-junction mirror pair (readers
///             score 102/102; a blind fixed-turn pet ~102 on its favored member
///             and ~120 on the other). Longer mirror families finish in more
///             steps, so the bar is PER-CHAPTER config (qualityBarX10) — only
///             115 on the 1J family is MEASURED;
///           - RE-IMPRINT ON NON-READERS: the research re-rolls weights + walk
///             when the gate is not reached; the product re-imprint is REBIRTH
///             (WorldCampaign budFromPet/budFromBud into the same slot — a
///             fresh mutation draw of the parent, 1 USDC like every budding).
///             Chapter state is keyed on WorldCampaign.budGeneration, so a
///             reborn bud restarts the chapter from zero (fresh arc, fresh walk,
///             not passed).
///         A chapter is BOUND to one world (its rung of that world's arc — the
///         M5 chapter is registered against W1 "Movement"); buds of other
///         worlds cannot drill or sit it.
contract MirrorChapter {
    // --- measured constants (mirror WorldCampaign's training cfg) -----------
    uint8 public constant SLOTS = 9; // mirrors WorldCampaign.SLOTS
    uint32 public constant TRAIN_CAP_PER_TX = 16;
    uint32 public constant NN_ALPHA_PPM = 6_250;
    uint32 public constant TABULAR_ALPHA_PPM = 100_000;
    uint256 public constant EXAM_RACES = 8; // per mirror, at production nerves
    uint8 public constant EXAM_EPS = 4;     // production nerves (D5)
    uint16 public constant EXAM_DNF = 100;  // DNF sentinel steps (matches the sims)

    // --- wiring / auth ------------------------------------------------------
    QRaceEngine public immutable engine;
    WorldCampaign public immutable wc;
    address public owner;

    // --- chapters -----------------------------------------------------------
    /// A chapter is a set of true mirror PAIRS (A[i] mirrors B[i]) plus a
    /// both-mirrors time bar. The LAST pair (index pairsA.length-1) is the
    /// HELD-OUT eval pair: it is NEVER trainable and is the one passChapter
    /// examines — certification is transfer to a pair the flash cards never
    /// drilled, by construction. All earlier pairs are the trainable deck.
    struct Chapter {
        uint256[] pairsA;
        uint256[] pairsB;
        uint32 qualityBarX10;
        uint32 worldId; // the WorldCampaign world this chapter is a rung of
        bool live;
    }

    /// Flash-card block length (Gate3FinalSim.trainMirror: 8 races per member).
    uint32 public constant CARD_BLOCK = 8;

    uint32 public chapterCount;
    mapping(uint32 => Chapter) internal chapters;

    /// Per-bud chapter progress, keyed on (player, chapterId, slot, bud
    /// GENERATION): a reborn bud (re-imprint) gets a fresh record.
    struct Progress {
        uint32 races;  // chapter-local flash-card races
        bool passed;   // passed the held-out quality exam
    }
    mapping(bytes32 => Progress) internal _progress;
    error NotOwner();
    error BadChapter();
    error WrongWorld();   // bud's world is not the chapter's world
    error PairLenMismatch();
    error TooFewPairs();
    error ZeroBar();
    error BadPair();      // the held-out eval pair is never trainable
    error BadSlot();
    error NoBud();
    error BudIsCertified(); // the plasticity law: certified = frozen
    error TooManyRaces();
    error GatedWorld();   // the probe-gated curriculum owns this world's training (M5 retired, 2026-10-02)

    event ChapterRegistered(uint32 indexed chapterId, uint32 indexed worldId, uint256 pairs, uint256 evalPairIdx, uint32 qualityBarX10);
    event ChapterTrained(
        address indexed player, uint32 indexed chapterId, uint32 indexed worldId, uint8 slot, uint256 pairIdx, uint32 races, uint32 lifetime
    );
    event ChapterPassed(
        address indexed player, uint32 indexed chapterId, uint32 indexed worldId, uint8 slot, uint32 meanAX10, uint32 meanBX10, bool passed
    );

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(QRaceEngine _engine, WorldCampaign _wc) {
        engine = _engine;
        wc = _wc;
        owner = msg.sender;
    }

    // -------------------------------------------------------------- chapters
    /// Register a chapter: paired mirror trackIds (A[i] and B[i] are true
    /// mirrors of each other) and the both-mirrors time bar. The realm-channel
    /// mirror tracks are authored by the owner via TrackManager.addRealmTrack
    /// (channel-painted correct corridor, flag-aliased junctions) — see the
    /// test builders / CurriculumM5Sim._buildMirror. The last pair is the
    /// held-out exam pair, so at least 2 pairs are required (>=1 to drill, 1
    /// to test transfer on).
    function registerChapter(
        uint32 worldId,
        uint256[] calldata mirrorPairsA,
        uint256[] calldata mirrorPairsB,
        uint32 qualityBarX10
    ) external onlyOwner returns (uint32 chapterId) {
        (,,, bool wLive,,,) = wc.worldInfo(worldId);
        if (!wLive) revert WrongWorld();
        _notGated(worldId);
        if (mirrorPairsA.length != mirrorPairsB.length) revert PairLenMismatch();
        if (mirrorPairsA.length < 2) revert TooFewPairs();
        if (qualityBarX10 == 0) revert ZeroBar();
        chapterId = ++chapterCount;
        Chapter storage c = chapters[chapterId];
        c.pairsA = mirrorPairsA;
        c.pairsB = mirrorPairsB;
        c.qualityBarX10 = qualityBarX10;
        c.worldId = worldId;
        c.live = true;
        emit ChapterRegistered(chapterId, worldId, mirrorPairsA.length, mirrorPairsA.length - 1, qualityBarX10);
    }

    /// M5 RETIRED on probe-gated worlds (2026-10-02, design-vs-implementation
    /// audit #3, research/campaign-trials.md §12, MEASURED on chain by
    /// test/M5FlowSim.t.sol): on the flow W1, certified buds pass the M5 exam
    /// 1/24 untrained and 0/24 after 64 flash-card races, while the drilling —
    /// full eps arc, full alpha, no rung locks, no rehearsal: it trains AROUND
    /// the gate — cuts W1 retention (all four rung probes pass) from 22/24 to
    /// 5/24. The W1 Trial has no signposts, so sign reading cannot be a rung it
    /// tests (owner ruling 2026-10-02 #2). A chapter is refused on, and stops
    /// training buds of, any world whose curriculum gate is armed.
    function _notGated(uint32 worldId) internal view {
        (WorldCampaign.Gate memory g,,,,,) = wc.gateInfo(worldId);
        if (g.probeRaces != 0) revert GatedWorld();
    }

    // -------------------------------------------------------------- training
    /// The progress key for the caller's CURRENT bud in `slot` (generation-
    /// scoped: rebirth = re-imprint = a fresh record).
    function _key(address player, uint32 chapterId, uint32 worldId, uint8 slot) internal view returns (bytes32) {
        return keccak256(abi.encodePacked(player, chapterId, slot, wc.budGeneration(player, worldId, slot)));
    }

    /// Flash-card training: raise the caller's WorldCampaign bud on ALTERNATING
    /// true mirrors of one TRAINABLE pair in blocks of CARD_BLOCK races (A for
    /// 8, B for 8, ... — Gate3's measured flash card), so the realm channel is
    /// the only consistent cross-race predictor of the correct side (finding
    /// #14). Epsilon continues the bud's youth arc (campaign races + chapter
    /// races, GRR cooling, floor 15); alpha per kind; mask 0 (youth full TD);
    /// nnExtInputs on (the pet must see the world channel). Certified buds can
    /// never train (finding #19), matching the campaign's own guard.
    function trainChapter(uint32 chapterId, uint32 worldId, uint8 slot, uint256 pairIdx, uint32 n) external {
        if (n == 0 || n > TRAIN_CAP_PER_TX) revert TooManyRaces();
        if (slot >= SLOTS) revert BadSlot();
        Chapter storage c = chapters[chapterId];
        if (!c.live) revert BadChapter();
        if (worldId != c.worldId) revert WrongWorld();
        // the held-out exam pair (last index) is never trainable
        if (pairIdx + 1 >= c.pairsA.length) revert BadPair();

        (bool exists, bool certified, uint32 wcRaces,, uint256 id) = wc.budInfo(msg.sender, worldId, slot);
        if (!exists) revert NoBud();
        if (certified) revert BudIsCertified();
        _notGated(worldId);

        Progress storage pr = _progress[_key(msg.sender, chapterId, worldId, slot)];
        uint32 base = pr.races;
        uint256[2] memory trk = [c.pairsA[pairIdx], c.pairsB[pairIdx]];
        uint8 kind = engine.brainKind(id);
        uint32 walk;
        unchecked {
            walk = uint32(uint256(keccak256(abi.encodePacked("MC.walk", msg.sender, chapterId, worldId, slot, wc.budGeneration(msg.sender, worldId, slot)))));
        }

        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        uint16 v = wc.worldRules(worldId); // the world's pinned rules version
        for (uint32 s; s < n; s++) {
            uint32 g = base + s; // chapter-local race index (drives the cards)
            uint32 arc = wcRaces + g; // youth-arc index (drives eps + seed)
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            // GRR cooling: drop = races*8/10, floor 15 (the measured arc)
            uint256 drop = uint256(arc) * 8 / 10;
            cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.alphaPpm = kind == 0 ? TABULAR_ALPHA_PPM : NN_ALPHA_PPM;
            cfg.nnExtInputs = true; // read the world channel (the sign)
            // cfg.nnTrainMask stays 0: youth full TD, chapter is pre-Ghost.
            unchecked {
                cfg.seed = walk + arc * 137;
            }
            // the flash card: CARD_BLOCK races on A, then CARD_BLOCK on B
            CampaignLib.race(engine, v, msg.sender, ids, trk[(g / CARD_BLOCK) & 1], cfg);
        }
        uint32 lifetime = base + n;
        pr.races = lifetime;
        emit ChapterTrained(msg.sender, chapterId, worldId, slot, pairIdx, n, lifetime);
    }

    // ------------------------------------------------------------------ exam
    /// The chapter's certification: eval BOTH mirrors of the HELD-OUT pair
    /// (the last pair, never drilled) — EXAM_RACES eval races each at
    /// production nerves, weights untouched. BOTH per-mirror means must be
    /// <= the chapter's qualityBar to pass: a blind pet aces one member and
    /// pays the detour on its mirror, so only a genuine sign-reader clears
    /// both. Emits ChapterPassed and stores the passed state per
    /// (player, chapterId, worldId, slot).
    function passChapter(uint32 chapterId, uint32 worldId, uint8 slot)
        external
        returns (uint32 meanAX10, uint32 meanBX10, bool passed)
    {
        if (slot >= SLOTS) revert BadSlot();
        Chapter storage c = chapters[chapterId];
        if (!c.live) revert BadChapter();
        if (worldId != c.worldId) revert WrongWorld();
        (bool exists,,,, uint256 id) = wc.budInfo(msg.sender, worldId, slot);
        if (!exists) revert NoBud();

        uint256 evalIdx = c.pairsA.length - 1;
        uint16 v = wc.worldRules(worldId);
        meanAX10 = _examMean(id, c.pairsA[evalIdx], v);
        meanBX10 = _examMean(id, c.pairsB[evalIdx], v);
        passed = meanAX10 <= c.qualityBarX10 && meanBX10 <= c.qualityBarX10;
        if (passed) _progress[_key(msg.sender, chapterId, worldId, slot)].passed = true;
        emit ChapterPassed(msg.sender, chapterId, worldId, slot, meanAX10, meanBX10, passed);
    }

    /// EXAM_RACES eval races at production nerves on one mirror; mean*10 with a
    /// DNF sentinel. Read-only (never training) — the exam never mutates
    /// weights, so attempts are free beyond gas. Seeds are the fixed sims exam
    /// draw (the held-out pair is never trained, so there is nothing to grind).
    function _examMean(uint256 id, uint256 trk, uint16 v) internal returns (uint32 mx10) {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        uint32 total;
        for (uint32 r; r < EXAM_RACES; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](1);
            cfg.raceEps[0] = EXAM_EPS;
            cfg.nnExtInputs = true;
            unchecked {
                cfg.seed = 70_000 + r * 977;
            }
            (, bool fin, uint16 steps) = CampaignLib.race(engine, v, msg.sender, ids, trk, cfg);
            total += fin ? steps : EXAM_DNF;
        }
        mx10 = total * 10 / uint32(EXAM_RACES);
    }

    // ----------------------------------------------------------------- views
    /// Chapter-local flash-card races of the player's CURRENT bud in `slot`.
    function chapterRaces(address player, uint32 chapterId, uint32 worldId, uint8 slot) external view returns (uint32) {
        return _progress[_key(player, chapterId, worldId, slot)].races;
    }

    /// Whether the player's CURRENT bud in `slot` passed the chapter exam (a
    /// reborn bud reads false until it passes again).
    function chapterPassed(address player, uint32 chapterId, uint32 worldId, uint8 slot) external view returns (bool) {
        return _progress[_key(player, chapterId, worldId, slot)].passed;
    }

    function chapterWorld(uint32 chapterId) external view returns (uint32) {
        return chapters[chapterId].worldId;
    }

    function chapterInfo(uint32 chapterId)
        external
        view
        returns (uint256[] memory pairsA, uint256[] memory pairsB, uint32 qualityBarX10, bool live, uint256 evalPairIdx)
    {
        Chapter storage c = chapters[chapterId];
        return (c.pairsA, c.pairsB, c.qualityBarX10, c.live, c.pairsA.length == 0 ? 0 : c.pairsA.length - 1);
    }
}
