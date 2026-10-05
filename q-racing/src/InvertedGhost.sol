// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {QRaceEngine} from "./QRaceEngine.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {CampaignLib} from "./CampaignLib.sol";
import {WorldRegistry, MS_WIN_EVENT_COUNT} from "./WorldRegistry.sol";

interface IIGRegistry {
    function worldSpec(uint32 worldId)
        external
        view
        returns (
            address creator,
            uint256[] memory rungTracks,
            uint256 trialTrack,
            uint32 barX10,
            uint16 dnf,
            uint16 maxTicks,
            uint64 registeredAt,
            string memory name
        );
    function worldKind(uint32 worldId) external view returns (bool openCurriculum, uint32 parentWorld);
    function worldModeSpec(uint32 worldId) external view returns (bool hasMode, WorldRegistry.ModeSpec memory mode);
    function dailiesOf(uint32 worldId) external view returns (WorldRegistry.DailiesTerms memory);
}

interface IIGPublisher {
    function publisherOf(uint256 trackId) external view returns (address author, uint64 publishedAt, bool found);
}

interface IIGTracks {
    function getTrack(uint256 id)
        external
        view
        returns (uint8 w, uint8 h, uint16 fastestTickTime, bytes memory tiles, bytes memory progress, bytes memory starts);
}

interface IIGPetNFT {
    function ownerOf(uint256 tokenId) external view returns (address);
}

interface IIGBuds {
    function budInfo(address player, uint32 worldId, uint8 slot)
        external
        view
        returns (bool exists, bool certified, uint32 races, uint32 trials, uint256 carId);
}

/// @title InvertedGhost — the ghost side of an OPEN world: ghost spec, bud-fee pot, scoring
/// @notice research/inverted-ghost.md. A world is always curriculum + trial; the
///         Inverted-Ghost TOGGLE (WorldRegistry.registerOpenWorld) is a world
///         whose creator supplies only the trial side and leaves the curriculum
///         open. This contract holds what turns that trial into a challenge:
///
///   1. postChallenge — the open world's creator (permissionless: any creator)
///      posts a GhostSpec (what the trial races against), a BUD-FEE asset (CDT
///      or BYTES only — owner ruling) and amount, and an OWNER FEE (bps of each bud fee to the poster). All three
///      are IMMUTABLE once posted (no setter — the poster cannot rug entrants).
///      There is NO deadline (owner ruling 2026-09-27): the pot runs until
///      someone wins — deadlines would reward posting unbeatable worlds.
///        GhostSpec kinds (owner 2026-09-27: the ghost SOURCE is undecided, so it
///        is abstracted and the trial race is defined per kind):
///          TIME_BAR — LIVE. The ghost is a target time on the trial track:
///                     the poster's MULTIPLE (GhostSpec.multipleBps) of the
///                     trial's time-optimal finish (CampaignLib.optimalTicks,
///                     computed at posting). No brain. (EVENT_COUNT worlds keep
///                     the registered tally bar.)
///          SCRIPTED — LIVE: a poster move-sequence (+ optional duel stream),
///                     validated ONCE at posting by solo simulation on the trial
///                     track under the world's ModeSpec and pinned rules version
///                     (engine.validateScript[Rules]: every move legal AND the
///                     car finishes — so EVENT_COUNT worlds, which disarm the
///                     finish, cannot post one), registered as the engine's
///                     scripted car (brain kind 255) at ghostCarIdOf(world)
///                     (replays/UIs; never raced); its solo finish time
///                     (scriptedGhostTicks) is the BEST time the poster's
///                     MULTIPLE applies to. Owner ruling 2026-09-28: a near-
///                     optimal script cannot be beaten head-to-head (§10) and
///                     with no contact the race is purely time, so the trial
///                     is solo, per race, against that time bar.
///        MULTIPLE OF BEST TIME (TIME_BAR + SCRIPTED, research/inverted-
///        ghost.md §5b): certified iff EVERY one of the 8 races finishes within
///        barTicks = ceil(best * multipleBps / 10_000); multiples in
///        >= 1.00x with the bar inside the tick budget — < 1.00x of the optimum
///        is impossible (InsaneMultiple).
///          BRAIN    — LIVE (owner ruling 2026-09-27: "see what people do with
///                     it"; constructor flag brainGhostEnabled = true at deploy,
///                     kept as a kill-switch): a frozen exact clone of a
///                     poster-controlled brain, raced head-to-head (8/8 wins,
///                     no contact) AND the registered bar (sanity band).
///   2. enroll — an ENTRY world (WorldRegistry.registerEntryWorld: someone's own
///      Workshop tracks — or public FamilyTracks draws — as rungs + the
///      inherited trial, and its MANDATORY probe gate, armed in the
///      registration tx since 2026-10-04: every enrollable entry is gated)
///      opts into the challenge (enrolment decides SCORING).
///      Byte-identical copies of the trial track, or of another entrant's
///      Workshop rungs, are rejected (per-challenge content ledger; family
///      draws are public content and claim nothing).
///   3. onBud — THE POT IS FUNDED BY BUD FEES (owner ruling 2026-09-27; no
///      poster-funded pot). Entries are TRACK COHORTS for beating the IG, so
///      EVERY bud into ANY entry of a posted IG pays the overarching IG world
///      (owner ruling 2026-10-03; entries have no dailies of their own):
///        LIVE (unwon): the IG's fee (CDT or BYTES + poster-chosen amount;
///          0 = free). SafeERC20 pull; the MEASURED balance delta is split:
///          ownerFeeBps (0..100%, uncapped by owner ruling) to the poster
///          (pull-accrued in `owed`), the rest to the WINNER'S POT;
///        WON: the IG world's CHALLENGE DAILY (the open world's DailiesTerms,
///          chosen by the poster at creation: its bud fee, owner share to the
///          poster + the rest to the challenge-daily pot; charged by
///          CommunityLoops), or — if the poster chose no dailies — ONLY the
///          poster's owner share of the IG fee (feeAmount * ownerFeeBps).
///      Deposits to the challenge-daily pot never reach the winner's pot.
///   4. onCertified — CommunityCampaign reports every ghost-trial certification.
///      The FIRST eligible certification wins the whole pot: 50% to the winning
///      curriculum's author, 50% to the certifying player (same address -> 100%),
///      pull-based. Every eligible certification lands on the leaderboard.
///
/// NO PROTOCOL RAKE: the pot goes 100% to the winners; the only cut of a bud fee
/// is the poster's declared, immutable owner fee (any share up to 100% — owner
/// ruling: no cap; budders see it before paying).
///
/// ELIGIBILITY (documented anti-grind rules, flagged for owner):
///   - the certifying bud must be rooted DIRECTLY from a PetNFT pet (fromPet);
///   - every eligible certification scores: there is NO scored-attempt cap
///     (owner ruling 2026-09-28 — luck-grinding is answered by picking the
///     multiple (or BRAIN bar) from the calibration sim's difficulty bands,
///     test/CalibrateTrialSim.t.sol; on-chain, < 1.00x of the optimum and
///     insane BRAIN bars are rejected as provably impossible/trivial).
///   The poster MAY enter their own challenge (owner ruling 2026-09-27).
contract InvertedGhost {
    using SafeERC20 for IERC20;

    uint256 public constant BPS = 10_000;
    /// Share of the pot to the winning entry's curriculum author; the rest goes
    /// to the certifying player. 50/50 (owner ruling 2026-09-27).
    uint256 public constant AUTHOR_SHARE_BPS = 5_000;
    /// Owner fee bound: 100% (owner ruling 2026-09-27 — no cap below that).
    uint256 public constant MAX_OWNER_FEE_BPS = 10_000;

    uint8 public constant GHOST_TIME_BAR = CampaignLib.GHOST_TIME_BAR;
    uint8 public constant GHOST_SCRIPTED = CampaignLib.GHOST_SCRIPTED;
    uint8 public constant GHOST_BRAIN = CampaignLib.GHOST_BRAIN;

    // BRAIN-kind ghost source kinds (recorded as provenance)
    uint8 public constant SRC_PET = 0;
    uint8 public constant SRC_COMMUNITY_BUD = 1;
    uint8 public constant SRC_CAMPAIGN_BUD = 2;

    QRaceEngine public immutable engine;
    IIGRegistry public immutable registry;
    IIGPublisher public immutable workshop;
    IIGTracks public immutable tracks;
    IIGPetNFT public immutable petNFT;
    IIGBuds public immutable campaign;       // CommunityCampaign (the only onBud/onCertified caller)
    IIGBuds public immutable worldCampaign;  // may be address(0)
    bool public immutable brainGhostEnabled; // BRAIN kind gate (true at deploy; kill-switch)
    /// The ONLY bud-fee assets (owner ruling 2026-09-27): fixed at construction.
    /// Both are plain ERC20s with standard approve/transferFrom — Bytes.sol
    /// (q-racing BYTES) implements allowance-checked transferFrom for ANY
    /// spender (not minter-only), and CDT (Membrane MembraneToken; MockCDT in
    /// tests inherits Bytes) is a plain 18-decimal ERC20 — so the pot is REAL
    /// escrowed balance via SafeERC20 pull/push, not a burn/mint ledger.
    IERC20 public immutable cdt;
    IERC20 public immutable bytesToken;
    uint8 public constant FEE_CDT = 0;
    uint8 public constant FEE_BYTES = 1;

    /// What the trial races against. Only the fields of the chosen kind matter.
    struct GhostSpec {
        uint8 kind;        // GHOST_TIME_BAR | GHOST_SCRIPTED | GHOST_BRAIN
        // BRAIN: the poster-controlled source brain
        uint8 sourceKind;  // SRC_PET | SRC_COMMUNITY_BUD | SRC_CAMPAIGN_BUD
        uint256 petId;
        uint32 srcWorldId;
        uint8 srcSlot;
        // SCRIPTED: the poster's script (QRaceEngine scripted car: MOVES, one
        // action byte per tick, optionally 0xFF + a per-duel-round choice stream)
        bytes script;
        // TIME_BAR / SCRIPTED on racing worlds: the difficulty knob, a MULTIPLE
        // of the best time in bps (10_000 = 1.00x; the bar must stay inside the
        // tick budget). Must be
        // 0 for BRAIN and for EVENT_COUNT worlds (they use the registered bar).
        uint16 multipleBps;
    }

    struct Challenge {
        bool posted;
        uint8 kind;
        address poster;
        // ghost
        uint16 trialPar;      // BFS par of the trial track at posting (TIME_BAR reference)
        uint256 ghostCarId;   // BRAIN only (0 otherwise)
        uint8 sourceKind;     // BRAIN provenance
        uint32 sourceWorldId;
        uint8 sourceSlot;
        uint256 sourceCarId;
        uint64 postedAt;
        // pot (funded by bud fees)
        IERC20 feeToken;
        uint256 feeAmount;    // per bud; 0 = free IG
        uint16 ownerFeeBps;   // poster's share of each bud fee (<= 100%), immutable
        uint256 pot;          // measured receipts net of the owner fee
        uint256 ownerEarned;  // lifetime owner-fee accrual (informational)
        bytes32 trialHash;    // content hash of the trial track (copy guard)
        // winner (first eligible certification) — irreversible once set
        uint32 winnerEntry;
        address winnerPlayer;
        uint32 winnerRaces;
        uint64 wonAt;
        // SCRIPTED: the ghost's own solo finish time on the trial (validateScript)
        uint16 ghostTicks;
        // MULTIPLE OF BEST TIME (TIME_BAR / SCRIPTED racing; 0 otherwise)
        uint16 bestTicks;    // optimalTicks (TIME_BAR) | ghostTicks (SCRIPTED)
        uint16 multipleBps;  // the poster's multiple, bps
        uint16 barTicks;     // ceil(bestTicks * multipleBps / 10_000): every race must finish within it
    }

    struct Cert {
        uint32 entry;
        address player;
        uint8 slot;
        uint32 budRaces;   // the certifying bud's own training races
        uint32 entryRaces; // cumulative training races across the WHOLE entry (all buds, all players)
        uint32 attempt;
        uint64 at;
    }

    struct Claim {
        address creator;
        uint64 publishedAt;
        uint32 entry;
    }

    mapping(uint32 => Challenge) internal challenges;       // open worldId => challenge
    mapping(uint32 => Cert[]) internal certs;               // open worldId => scored certs, in order
    mapping(uint32 => bool) public enrolled;                // entry worldId => enrolled
    mapping(uint32 => bool) public copied;                  // entry worldId => disqualified (content copy)
    mapping(uint32 => mapping(bytes32 => Claim)) internal contentClaim; // open world => rung content => owner
    mapping(uint32 => mapping(address => uint256)) public owed; // open world => payee => fee-token owed (pull)

    uint256 private _lock = 1;

    error NotOpenWorld();
    error NotCreator();
    error AlreadyPosted();
    error OwnerFeeTooHigh(uint256 bps);
    error ZeroFeeToken();
    error BadFeeAsset(uint8 asset);
    error InsaneBar(uint32 barX10, uint16 dnf, uint16 par);
    error InsaneMultiple(uint16 multipleBps, uint16 bestTicks);
    error GhostKindDisabled(uint8 kind);
    error IllegalScript(uint16 illegalAt);
    error ScriptNoFinish();
    error BadSource();
    error NotYourBrain();
    error NotEntryWorld();
    error NoChallenge();
    error AlreadyEnrolled();
    error TrialCopy(uint256 trackId);
    error CopiedRung(uint256 trackId);
    error NotCampaign();
    error NothingToClaim();
    error Reentrant();

    event ChallengePosted(
        uint32 indexed openWorldId,
        address indexed poster,
        uint8 kind,
        address feeToken,
        uint256 feeAmount,
        uint16 ownerFeeBps,
        uint16 trialPar
    );
    event BrainGhostCloned(uint32 indexed openWorldId, uint256 ghostCarId, uint8 sourceKind, uint256 sourceCarId);
    event Enrolled(uint32 indexed openWorldId, uint32 indexed entryWorldId, address indexed author);
    event EntryDisqualified(uint32 indexed openWorldId, uint32 indexed entryWorldId, uint32 byEntry, uint256 trackId);
    event BudFeePaid(
        uint32 indexed openWorldId, uint32 indexed entryWorldId, address indexed player, uint256 received, uint256 ownerCut
    );
    event Certified(
        uint32 indexed openWorldId, uint32 indexed entryWorldId, address indexed player, uint32 budRaces, uint32 attempt, bool scored
    );
    event ChallengeWon(
        uint32 indexed openWorldId, uint32 indexed entryWorldId, address author, address player, uint256 authorShare, uint256 playerShare
    );
    event Claimed(uint32 indexed openWorldId, address indexed who, uint256 amount);

    modifier nonReentrant() {
        if (_lock != 1) revert Reentrant();
        _lock = 2;
        _;
        _lock = 1;
    }

    constructor(
        QRaceEngine _engine,
        IIGRegistry _registry,
        IIGPublisher _workshop,
        IIGTracks _tracks,
        IIGPetNFT _petNFT,
        IIGBuds _campaign,
        IIGBuds _worldCampaign,
        IERC20 _cdt,
        IERC20 _bytes,
        bool _brainGhostEnabled
    ) {
        if (address(_cdt) == address(0) || address(_bytes) == address(0)) revert ZeroFeeToken();
        cdt = _cdt;
        bytesToken = _bytes;
        engine = _engine;
        registry = _registry;
        workshop = _workshop;
        tracks = _tracks;
        petNFT = _petNFT;
        campaign = _campaign;
        worldCampaign = _worldCampaign;
        brainGhostEnabled = _brainGhostEnabled;
    }

    // ------------------------------------------------------------------ post
    /// Immutable challenge terms chosen by the poster at posting.
    struct Terms {
        uint8 feeAsset;        // FEE_CDT | FEE_BYTES
        uint256 feeAmount;     // per bud; 0 = free IG
        uint16 ownerFeeBps;    // poster's share of each bud fee, 0..10_000
    }

    /// Post the challenge for YOUR open world (any open-world creator). `spec`
    /// picks what the trial races against (TIME_BAR live; SCRIPTED/BRAIN gated,
    /// see header). `feeAsset` (FEE_CDT | FEE_BYTES — no other token) and
    /// `feeAmount`: the per-bud fee every bud into an enrolled entry pays while
    /// the challenge is live (amount 0 = free IG). `ownerFeeBps`: the poster's share of each
    /// received fee (<= MAX_OWNER_FEE_BPS); the rest funds the pot. All immutable.
    /// DIFFICULTY (owner ruling 2026-09-28: always a multiple of the best
    /// time): TIME_BAR and SCRIPTED racing ghosts take `spec.multipleBps` of
    /// the best time (the trial's optimalTicks / the script's validated
    /// ticks), >= MIN_MULTIPLE_BPS (1.00x) with the bar strictly inside the
    /// tick budget, else InsaneMultiple (< 1.00x of the optimum is impossible, and
    /// with no pot deadline an impossible bar would lock the pot forever).
    /// BRAIN ghosts and EVENT_COUNT worlds keep the registered bar, which must
    /// pass the SANITY BAND (CampaignLib.barSane), else InsaneBar. Pick the
    /// multiple from the calibration sim's bands (test/CalibrateTrialSim.t.sol).
    function postChallenge(uint32 openWorldId, GhostSpec calldata spec, Terms calldata terms)
        external
        nonReentrant
    {
        IERC20 feeToken;
        if (terms.feeAsset == FEE_CDT) feeToken = cdt;
        else if (terms.feeAsset == FEE_BYTES) feeToken = bytesToken;
        else revert BadFeeAsset(terms.feeAsset);
        Challenge storage c = challenges[openWorldId];
        if (c.posted) revert AlreadyPosted();
        if (terms.ownerFeeBps > MAX_OWNER_FEE_BPS) revert OwnerFeeTooHigh(terms.ownerFeeBps);
        (uint16 par, bytes32 trialHash, uint16 best, bool timed) = _checkWorld(openWorldId, spec);

        if (spec.kind == CampaignLib.GHOST_BRAIN) {
            if (!brainGhostEnabled) revert GhostKindDisabled(spec.kind);
            _postBrain(c, openWorldId, spec);
        } else if (spec.kind == CampaignLib.GHOST_SCRIPTED) {
            _postScripted(c, openWorldId, spec.script);
        } else if (spec.kind != CampaignLib.GHOST_TIME_BAR) {
            revert GhostKindDisabled(spec.kind);
        }

        c.posted = true;
        c.kind = spec.kind;
        c.poster = msg.sender;
        c.trialPar = par;
        c.postedAt = uint64(block.timestamp);
        c.feeToken = feeToken;
        c.feeAmount = terms.feeAmount;
        c.ownerFeeBps = terms.ownerFeeBps;
        c.trialHash = trialHash;
        if (timed) _setMultiple(c, openWorldId, spec.kind == CampaignLib.GHOST_SCRIPTED ? c.ghostTicks : best, spec.multipleBps);
        emit ChallengePosted(openWorldId, msg.sender, spec.kind, address(feeToken), terms.feeAmount, terms.ownerFeeBps, par);
    }

    /// Poster + world-kind checks; returns the trial's BFS par, content hash,
    /// and whether the ghost is TIMED (a multiple of the best time: TIME_BAR /
    /// SCRIPTED on a racing world) with TIME_BAR's best (optimalTicks). An
    /// untimed ghost (BRAIN, or an EVENT_COUNT world) keeps the registered bar
    /// under the sanity band and must leave multipleBps 0.
    function _checkWorld(uint32 openWorldId, GhostSpec calldata spec)
        internal
        view
        returns (uint16 par, bytes32 trialHash, uint16 best, bool timed)
    {
        (bool open,) = registry.worldKind(openWorldId);
        if (!open) revert NotOpenWorld();
        (address creator,, uint256 trialTrack, uint32 barX10, uint16 dnf,,,) = registry.worldSpec(openWorldId);
        if (creator != msg.sender) revert NotCreator();
        (uint8 w, uint8 h, uint16 p, bytes memory tiles,, bytes memory starts) = tracks.getTrack(trialTrack);
        (, WorldRegistry.ModeSpec memory m) = registry.worldModeSpec(openWorldId);
        timed = spec.kind != CampaignLib.GHOST_BRAIN && m.winCondition != MS_WIN_EVENT_COUNT;
        if (!timed) {
            if (spec.multipleBps != 0) revert InsaneMultiple(spec.multipleBps, 0);
            if (!CampaignLib.barSane(m, barX10, dnf, p, tiles)) revert InsaneBar(barX10, dnf, p);
        } else if (spec.kind == CampaignLib.GHOST_TIME_BAR) {
            best = CampaignLib.optimalTicks(w, h, tiles, starts);
        }
        return (p, keccak256(abi.encodePacked(w, h, tiles)), best, timed);
    }

    /// The multiple-of-best-time difficulty: sane iff multiple >= 1.00x and the
    /// per-race time bar lies strictly inside the tick budget (maxTicks 0 = the
    /// engine default, 100; a bar at/over the budget is no time requirement).
    /// optimalTicks is the time-optimal finish, so a multiple below 1.00x can
    /// never be met (the pot would lock forever).
    function _setMultiple(Challenge storage c, uint32 openWorldId, uint16 best, uint16 multipleBps) internal {
        (,,,,, uint16 maxTicks,,) = registry.worldSpec(openWorldId);
        uint16 bar = CampaignLib.barTicksOf(best, multipleBps);
        if (multipleBps < CampaignLib.MIN_MULTIPLE_BPS || bar >= (maxTicks == 0 ? 100 : maxTicks)) {
            revert InsaneMultiple(multipleBps, best);
        }
        c.bestTicks = best;
        c.multipleBps = multipleBps;
        c.barTicks = bar;
    }

    /// The open world's pinned rules version (entries inherit it).
    function _rules(uint32 openWorldId) internal view returns (uint16) {
        (, WorldRegistry.ModeSpec memory m) = registry.worldModeSpec(openWorldId);
        return CampaignLib.rulesOf(m);
    }

    /// SCRIPTED ghost: validate the script ONCE by solo simulation on the trial
    /// track (the world's tick budget + ModeSpec, its pinned rules version),
    /// require every move legal AND a finish, record the finish time, and
    /// register it as the engine's scripted car under the "IG.ghost" id. The
    /// car is immutable, never learns, and refuses every brain op (no one can
    /// bud or clone from it).
    function _postScripted(Challenge storage c, uint32 openWorldId, bytes calldata script) internal {
        (,, uint256 trialTrack,,, uint16 maxTicks,,) = registry.worldSpec(openWorldId);
        (, WorldRegistry.ModeSpec memory m) = registry.worldModeSpec(openWorldId);
        uint16 v = CampaignLib.rulesOf(m);
        QRaceEngine.RaceCfg memory cfg = CampaignLib.trialCfg(maxTicks, 0, 0, m);
        (bool legal, bool finishes, uint16 ticks, uint16 illegalAt) = v == 1
            ? engine.validateScript(trialTrack, script, cfg)
            : engine.validateScriptRules(trialTrack, script, cfg, v);
        if (!legal) revert IllegalScript(illegalAt);
        if (!finishes) revert ScriptNoFinish();
        uint256 ghostCarId = ghostCarIdOf(openWorldId);
        engine.registerScriptedCar(ghostCarId, script);
        c.ghostCarId = ghostCarId;
        c.ghostTicks = ticks;
    }

    function _postBrain(Challenge storage c, uint32 openWorldId, GhostSpec calldata spec) internal {
        uint256 src = _resolveSource(spec.sourceKind, spec.petId, spec.srcWorldId, spec.srcSlot);
        uint256 ghostCarId = ghostCarIdOf(openWorldId);
        // RULES PIN: the clone is bound to the world's version before it is written
        CampaignLib.bindTo(engine, ghostCarId, _rules(openWorldId));
        CampaignLib.cloneFrozen(engine, src, ghostCarId, uint32(ghostCarId));
        c.ghostCarId = ghostCarId;
        c.sourceKind = spec.sourceKind;
        c.sourceWorldId = spec.srcWorldId;
        c.sourceSlot = spec.srcSlot;
        c.sourceCarId = src;
        emit BrainGhostCloned(openWorldId, ghostCarId, spec.sourceKind, src);
    }

    function _resolveSource(uint8 kind, uint256 petId, uint32 srcWorldId, uint8 srcSlot)
        internal
        view
        returns (uint256 carId)
    {
        if (kind == SRC_PET) {
            if (petNFT.ownerOf(petId) != msg.sender) revert NotYourBrain();
            return petId;
        }
        IIGBuds b;
        if (kind == SRC_COMMUNITY_BUD) b = campaign;
        else if (kind == SRC_CAMPAIGN_BUD) b = worldCampaign;
        else revert BadSource();
        if (address(b) == address(0)) revert BadSource();
        bool exists;
        (exists,,,, carId) = b.budInfo(msg.sender, srcWorldId, srcSlot);
        if (!exists) revert NotYourBrain();
    }

    // ---------------------------------------------------------------- enroll
    /// Enroll an ENTRY world into its parent's challenge (permissionless; the
    /// entry's author is its registry creator — the poster may enter too).
    /// Rejects: an unposted challenge, any rung
    /// whose CONTENT equals the trial track (TrialCopy — the id-level trial-not-
    /// a-rung rule extended to republished copies), and any rung whose content
    /// another author already claimed in this challenge (CopiedRung). Content
    /// ownership goes to the EARLIER Workshop publisher: if this entry's author
    /// published the content strictly earlier than the current claimant, the
    /// claimant's entry is disqualified (copied) and the claim moves here.
    function enroll(uint32 entryWorldId) external {
        (, uint32 parent) = registry.worldKind(entryWorldId);
        if (parent == 0) revert NotEntryWorld();
        Challenge storage c = challenges[parent];
        if (!c.posted) revert NoChallenge();
        if (enrolled[entryWorldId]) revert AlreadyEnrolled();
        (address author, uint256[] memory rungs,,,,,,) = registry.worldSpec(entryWorldId);

        for (uint256 i; i < rungs.length; i++) {
            bytes32 h = contentHash(rungs[i]);
            if (h == c.trialHash) revert TrialCopy(rungs[i]);
            (, uint64 publishedAt, bool found) = workshop.publisherOf(rungs[i]);
            // a FamilyTracks draw (the only non-Workshop rung the registry
            // accepts) is public content: anyone may use it, it claims nothing
            if (!found) continue;
            Claim storage cl = contentClaim[parent][h];
            if (cl.creator == address(0)) {
                cl.creator = author;
                cl.publishedAt = publishedAt;
                cl.entry = entryWorldId;
            } else if (cl.creator == author) {
                // the author's own content reused across their entries: fine
            } else if (publishedAt < cl.publishedAt) {
                // this author is the ORIGINAL publisher: the claimant copied it
                copied[cl.entry] = true;
                emit EntryDisqualified(parent, cl.entry, entryWorldId, rungs[i]);
                cl.creator = author;
                cl.publishedAt = publishedAt;
                cl.entry = entryWorldId;
            } else {
                revert CopiedRung(rungs[i]);
            }
        }
        enrolled[entryWorldId] = true;
        emit Enrolled(parent, entryWorldId, author);
    }

    // --------------------------------------------------------------- bud fee
    /// Called by CommunityCampaign on EVERY bud into an entry world. Entries
    /// are track cohorts for beating the IG (owner ruling 2026-10-03): every
    /// entry's bud fee goes to the overarching IG world, by PHASE —
    ///   - LIVE (posted, unwon), ANY entry (enrolled or not, copied or not:
    ///     enrolment decides scoring, not fees): the IG fee -> ownerFeeBps to the
    ///     poster (pull) + the rest to the WINNER'S POT;
    ///   - WON and the poster chose dailies at creation: not handled here
    ///     (returns false) — CommunityLoops charges the IG world's CHALLENGE
    ///     DAILY bud fee (registry.dailiesWorld(entry) == the open world: owner
    ///     share to the poster + the challenge-daily pot);
    ///   - WON without dailies: ONLY the poster's owner share of the IG fee
    ///     (feeAmount * ownerFeeBps; owner ruling 2026-09-28, kept);
    ///   - no challenge posted yet: not handled (the open world's dailies
    ///     terms, if any — CommunityLoops).
    /// Pulled from `player` (who approves THIS contract for the IG's fee
    /// token); splits use the MEASURED balance delta, never the nominal amount.
    function onBud(uint32 entryWorldId, address player) external nonReentrant returns (bool handled) {
        if (msg.sender != address(campaign)) revert NotCampaign();
        (, uint32 parent) = registry.worldKind(entryWorldId);
        Challenge storage c = challenges[parent];
        if (!c.posted) return false;
        uint256 received;
        uint256 ownerCut;
        if (!_closed(c)) {
            if (c.feeAmount == 0) return true; // free IG
            received = _pullFee(c, player, c.feeAmount);
            ownerCut = _ownerCut(c, parent, received * c.ownerFeeBps / BPS);
            c.pot += received - ownerCut;
        } else {
            if (registry.dailiesOf(parent).enabled) return false; // the challenge daily
            uint256 share = c.feeAmount * c.ownerFeeBps / BPS;
            if (share == 0) return true;
            received = _pullFee(c, player, share);
            ownerCut = _ownerCut(c, parent, received);
        }
        emit BudFeePaid(parent, entryWorldId, player, received, ownerCut);
        return true;
    }

    function _pullFee(Challenge storage c, address player, uint256 amt) internal returns (uint256 received) {
        IERC20 t = c.feeToken;
        uint256 b0 = t.balanceOf(address(this));
        t.safeTransferFrom(player, address(this), amt);
        // Measured delta: CDT and BYTES are not fee-on-transfer, so this equals
        // `amt` today; kept as cheap defense in depth (the pot can never
        // over-promise what it holds) rather than trusting the nominal amount.
        received = t.balanceOf(address(this)) - b0;
    }

    function _ownerCut(Challenge storage c, uint32 parent, uint256 cut) internal returns (uint256) {
        if (cut != 0) {
            owed[parent][c.poster] += cut;
            c.ownerEarned += cut;
        }
        return cut;
    }

    // ------------------------------------------------------------- scoring
    /// Called by CommunityCampaign after every ghost-trial certification in an
    /// entry world. Never reverts for an ineligible certification (the bud stays
    /// certified — it is an ordinary world); it just does not score.
    function onCertified(
        uint32 entryWorldId,
        address player,
        uint8 slot,
        uint32 budRaces,
        uint32 entryRaces,
        uint32 attempt,
        bool fromPet
    ) external {
        if (msg.sender != address(campaign)) revert NotCampaign();
        (, uint32 parent) = registry.worldKind(entryWorldId);
        Challenge storage c = challenges[parent];
        bool scored = c.posted && enrolled[entryWorldId] && !copied[entryWorldId] && fromPet;
        emit Certified(parent, entryWorldId, player, budRaces, attempt, scored);
        if (!scored) return;

        certs[parent].push(
            Cert({
                entry: entryWorldId,
                player: player,
                slot: slot,
                budRaces: budRaces,
                entryRaces: entryRaces,
                attempt: attempt,
                at: uint64(block.timestamp)
            })
        );
        if (c.winnerEntry == 0) {
            c.winnerEntry = entryWorldId;
            c.winnerPlayer = player;
            c.winnerRaces = budRaces;
            c.wonAt = uint64(block.timestamp);
            (address author,,,,,,,) = registry.worldSpec(entryWorldId);
            uint256 pot = c.pot;
            uint256 authorShare = pot * AUTHOR_SHARE_BPS / BPS;
            uint256 playerShare = pot - authorShare;
            // author == player (they wrote the curriculum AND raised the bud):
            // both halves accrue to the one address -> 100%.
            owed[parent][author] += authorShare;
            owed[parent][player] += playerShare;
            emit ChallengeWon(parent, entryWorldId, author, player, authorShare, playerShare);
        }
    }

    /// Pull what one challenge owes you, in its fee token: a winner's pot share
    /// and/or the poster's accrued owner fee (one ledger, one claim).
    function claim(uint32 openWorldId) external nonReentrant returns (uint256 amount) {
        amount = owed[openWorldId][msg.sender];
        if (amount == 0) revert NothingToClaim();
        owed[openWorldId][msg.sender] = 0;
        challenges[openWorldId].feeToken.safeTransfer(msg.sender, amount);
        emit Claimed(openWorldId, msg.sender, amount);
    }

    function _closed(Challenge storage c) internal view returns (bool) {
        return c.winnerEntry != 0;
    }

    // ----------------------------------------------------------------- views
    /// "IG.ghost" keccak domain — disjoint from every other engine carId family.
    function ghostCarIdOf(uint32 openWorldId) public pure returns (uint256) {
        return uint256(keccak256(abi.encodePacked("IG.ghost", openWorldId)));
    }

    /// The posted ghost (kind + engine car; UIs).
    function ghostOf(uint32 openWorldId) external view returns (bool posted, uint8 kind, uint256 ghostCarId) {
        Challenge storage c = challenges[openWorldId];
        return (c.posted, c.kind, c.ghostCarId);
    }

    /// Read by CommunityCampaign to run the ghost trial: `barTicks` != 0 means
    /// the TIMED rule (every race within barTicks, solo); 0 means the
    /// registered bar (BRAIN: + 8/8 head-to-head vs ghostCarId).
    function ghostTrialOf(uint32 openWorldId)
        external
        view
        returns (bool posted, uint8 kind, uint256 ghostCarId, uint16 barTicks)
    {
        Challenge storage c = challenges[openWorldId];
        return (c.posted, c.kind, c.ghostCarId, c.barTicks);
    }

    /// The multiple-of-best-time difficulty (all zero for untimed ghosts).
    function ghostDifficulty(uint32 openWorldId)
        external
        view
        returns (uint16 bestTicks, uint16 multipleBps, uint16 barTicks)
    {
        Challenge storage c = challenges[openWorldId];
        return (c.bestTicks, c.multipleBps, c.barTicks);
    }

    /// Track CONTENT identity: keccak(w, h, tiles). Two Workshop publishes of the
    /// same layout get distinct trackIds but the same hash.
    function contentHash(uint256 trackId) public view returns (bytes32) {
        (uint8 w, uint8 h,, bytes memory tiles,,) = tracks.getTrack(trackId);
        return keccak256(abi.encodePacked(w, h, tiles));
    }

    function isLive(uint32 openWorldId) external view returns (bool) {
        Challenge storage c = challenges[openWorldId];
        return c.posted && !_closed(c);
    }

    function challengeInfo(uint32 openWorldId)
        external
        view
        returns (
            bool posted,
            address poster,
            uint8 kind,
            uint16 trialPar,
            address feeToken,
            uint256 feeAmount,
            uint16 ownerFeeBps,
            uint256 pot,
            uint32 winnerEntry,
            address winnerPlayer,
            uint32 winnerRaces,
            uint64 wonAt
        )
    {
        Challenge storage c = challenges[openWorldId];
        return (
            c.posted,
            c.poster,
            c.kind,
            c.trialPar,
            address(c.feeToken),
            c.feeAmount,
            c.ownerFeeBps,
            c.pot,
            c.winnerEntry,
            c.winnerPlayer,
            c.winnerRaces,
            c.wonAt
        );
    }

    /// SCRIPTED ghost: its solo finish time on the trial (ticks, recorded at
    /// posting by validateScript) and the trial's BFS par. 0 ticks otherwise.
    function scriptedGhostTicks(uint32 openWorldId) external view returns (uint16 ticks, uint16 trialPar) {
        Challenge storage c = challenges[openWorldId];
        return (c.ghostTicks, c.trialPar);
    }

    /// BRAIN-kind ghost provenance (all zero for TIME_BAR).
    function ghostProvenance(uint32 openWorldId)
        external
        view
        returns (uint8 sourceKind, uint32 sourceWorldId, uint8 sourceSlot, uint256 sourceCarId, uint64 postedAt)
    {
        Challenge storage c = challenges[openWorldId];
        return (c.sourceKind, c.sourceWorldId, c.sourceSlot, c.sourceCarId, c.postedAt);
    }

    function certCount(uint32 openWorldId) external view returns (uint256) {
        return certs[openWorldId].length;
    }

    function certAt(uint32 openWorldId, uint256 i)
        external
        view
        returns (uint32 entry, address player, uint8 slot, uint32 budRaces, uint32 entryRaces, uint32 attempt, uint64 at)
    {
        Cert storage x = certs[openWorldId][i];
        return (x.entry, x.player, x.slot, x.budRaces, x.entryRaces, x.attempt, x.at);
    }

    /// Leaderboard filter B: FEWEST CUMULATIVE training races across the whole
    /// entry (every bud, every player) at its certification — measures the
    /// CURRICULUM's efficiency as a population experience, immune to the
    /// parallel-buds selection bias of filter A (fewestRaces). Cumulative races
    /// are non-decreasing, so an entry's minimum is its first scored cert.
    function fewestEntryRaces(uint32 openWorldId)
        external
        view
        returns (bool found, uint32 entry, address player, uint32 entryRaces)
    {
        Cert[] storage cs = certs[openWorldId];
        for (uint256 i; i < cs.length; i++) {
            if (copied[cs[i].entry]) continue;
            if (!found || cs[i].entryRaces < entryRaces) {
                found = true;
                entry = cs[i].entry;
                player = cs[i].player;
                entryRaces = cs[i].entryRaces;
            }
        }
    }

    /// Leaderboard filter A: FEWEST training races OF THE CERTIFYING BUD (the
    /// trainer's skill: reading the pet, choosing rungs) among scored certs (entries
    /// later disqualified as copies are skipped). Ties break to the earlier cert.
    function fewestRaces(uint32 openWorldId)
        external
        view
        returns (bool found, uint32 entry, address player, uint32 budRaces)
    {
        Cert[] storage cs = certs[openWorldId];
        for (uint256 i; i < cs.length; i++) {
            if (copied[cs[i].entry]) continue;
            if (!found || cs[i].budRaces < budRaces) {
                found = true;
                entry = cs[i].entry;
                player = cs[i].player;
                budRaces = cs[i].budRaces;
            }
        }
    }
}
