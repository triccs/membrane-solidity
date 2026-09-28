// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {QRaceEngine} from "./QRaceEngine.sol";
import {WorldRegistry} from "./WorldRegistry.sol";
import {CampaignLib} from "./CampaignLib.sol";

/// The WorldRegistry read surface a campaign runner needs (src/WorldRegistry.sol).
interface IWorldRegistryRead {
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
    function worldModeSpec(uint32 worldId) external view returns (bool hasMode, WorldRegistry.ModeSpec memory mode);
    function worldKind(uint32 worldId) external view returns (bool openCurriculum, uint32 parentWorld);
    function dailiesOf(uint32 worldId) external view returns (WorldRegistry.DailiesTerms memory);
    function dailiesWorld(uint32 worldId) external view returns (uint32);
}

interface ICCPetNFT {
    function ownerOf(uint256 tokenId) external view returns (address);
}

/// WorldCampaign's bud reader (keyed by player: passing msg.sender both
/// authenticates the caller and locates THEIR bud — the retired GhostChallenge idiom).
interface ICampaignBuds {
    function budInfo(address player, uint32 worldId, uint8 slot)
        external
        view
        returns (bool exists, bool certified, uint32 races, uint32 trials, uint256 carId);
}

/// The ghost side of an open world (src/InvertedGhost.sol).
interface IInvertedGhostHook {
    function ghostTrialOf(uint32 openWorldId)
        external
        view
        returns (bool posted, uint8 kind, uint256 ghostCarId, uint16 barTicks);
    function onBud(uint32 entryWorldId, address player) external returns (bool handled);
    function onCertified(
        uint32 entryWorldId,
        address player,
        uint8 slot,
        uint32 budRaces,
        uint32 entryRaces,
        uint32 attempt,
        bool fromPet
    ) external;
}

/// The fee-funded community DAILY layer (src/CommunityLoops.sol): charges a
/// normal world's owner-set bud fee (no-op when the world has none).
interface ICommunityLoopsHook {
    function onBud(uint32 worldId, address player) external;
}

/// @title CommunityCampaign — the play surface for permissionless WorldRegistry worlds
/// @notice The consumer WorldRegistry's header anticipated: the evolution-tree
///         loop WorldCampaign runs for owner-registered worlds (bud -> raise on
///         the rung tracks -> free Trial -> certify), run against ANY
///         WorldRegistry world. Worlds are fully playable here with or without
///         an Inverted Ghost challenge; the challenge layer (src/InvertedGhost.sol)
///         only adds a ghost-boss trial, a pot and a leaderboard on top.
///
/// SAME INVARIANTS AND MECHANICS AS WorldCampaign (shared via src/CampaignLib.sol):
///   - A pet enters a world ONLY AS A BUD: budFromPet self-crosses the pet's
///     brain into a NEW carId; the parent brain is read, never written. This is
///     the safety invariant that lets world rules (and, later, versioned rules
///     modules) be permissionless — no community world can touch a pet's brain.
///   - Certified buds never train again (finding #19, the plasticity law).
///   - The trial track is never a rung (WorldRegistry enforces it at
///     registration, including for entry worlds against the inherited trial).
///   - 9 slots per (player, world); budding into an occupied slot is rebirth.
///   - Trials are FREE FOREVER (owner ruling 2026-09-27 #5); training and
///     delete are free; no world fees.
///   - NO BUD FEE on community worlds (owner ruling 2026-09-27, revised): unlike
///     WorldCampaign's 1-USDC bud fee, budding here is free, because community
///     worlds have NO BYTES faucets — this contract mints nothing, and the
///     WorldLoops dailies / wagered ghost are campaign-only. The campaign fee
///     is a sybil gate on a faucet; with no faucet there is nothing to gate.
///     >>> IF a BYTES-minting (or otherwise value-emitting) surface is EVER
///     wired to community worlds (e.g. a registry-aware WorldLoops daily), that
///     surface MUST bring its own sybil gate — free buds here are unlimited. <<<
///     CREATOR-CHOSEN exceptions, all paid in CDT or BYTES, all NON-minting
///     (they only move budders' own fees around; owner rulings 2026-09-28):
///       - an Inverted-Ghost world while its challenge is LIVE: a bud into an
///         ENROLLED entry pays the poster's IG fee (winner pot + owner share;
///         InvertedGhost.onBud);
///       - any world whose creator chose DAILIES at creation
///         (WorldRegistry.DailiesTerms; an IG ENTRY's own terms, chosen by its
///         author — every bud into it after the IG is won, and any bud into
///         an un-enrolled entry): the dailies bud fee (owner share + the
///         world's dailies pot; CommunityLoops.onBud). Dailies pay ONLY from
///         that pot (bud fees + permissionless deposits) — never minted BYTES;
///       - a WON IG entry without dailies: nothing extra (free).
///
/// BUD carIds live in their OWN keccak domain ("CC.bud") — disjoint by
/// construction (2^-224) from WorldCampaign "WC.bud", the retired GhostChallenge "GC.bud",
/// WorldLoops "WL.frozen", InvertedGhost "IG.ghost", PetNFT's sequential ids,
/// GhostPack.GHOST_BASE and tier rival ids (the engine brain space is global).
///
/// WORLD KINDS (WorldRegistry.worldKind — the Inverted-Ghost toggle):
///   - normal world: rungs + trial -> solo Trial (8 eval races, bar), one tx.
///   - open world (openCurriculum): trial only — NOT directly playable (no
///     curriculum to raise a bud on); played through its entry worlds.
///   - entry world (parentWorld != 0): the entrant's rungs + the parent's trial.
///     Its Trial is the GHOST TRIAL, defined per GhostSpec kind (CampaignLib):
///     TIME_BAR / SCRIPTED (live, racing worlds) = 8 SOLO races, EVERY one
///     finishing within the poster's multiple of the best time (the trial's
///     optimal time / the script's validated time; owner ruling 2026-09-28,
///     research/inverted-ghost.md §5b — no head-to-head vs the script car);
///     TIME_BAR on an EVENT_COUNT world = the solo Trial vs the inherited
///     bar; BRAIN (live) = head-to-head vs the frozen ghost clone (8/8, no
///     contact) AND the bar. Always two-phase (commit, then settle on a future
///     blockhash) because a prize pot may ride on it. The bud is frozen (no
///     train / delete / rebirth) while a ghost trial is pending, so the seed is
///     unknowable when the brain is fixed.
///
/// RULES PIN: a world pins a rules-module version in its ModeSpec
/// (ModeSpec.rulesVersion, 0 == v1; entry worlds inherit the open world's).
/// _mode reads the spec; every bud is bound to the pinned version at budding
/// (CampaignLib.bindTo, before its brain is written) and every race of the
/// world runs under it (CampaignLib.race: v1 = the unchanged runRace). See
/// research/rules-modules.md §7.1.
contract CommunityCampaign {
    // --- constants ----------------------------------------------------------
    uint256 public constant SLOTS = 9;
    uint256 public constant TRIAL_RACES = 8;
    uint32 public constant TRAIN_CAP_PER_TX = 16;
    /// BRAIN ghost trial: the bud must WIN at least this many of the
    /// TRIAL_RACES head-to-head (no-contact) races (rank 0 vs the ghost) AND
    /// meet the world's bar. TIMED ghosts (TIME_BAR / SCRIPTED on racing
    /// worlds, owner ruling 2026-09-28) are solo: EVERY race within the
    /// ghost's barTicks (a multiple of the best time) — the same "8 of 8"
    /// against a no-contact ghost of that time, without racing it.
    /// 8/8 — MEASURED 2026-09-28 (research/inverted-ghost.md §10,
    /// test/GhostPassRuleSim.t.sol, #32 grind, 4 arms x 5 seeds x 40 attempts x
    /// 8 ghosts): the bar is what grind-proofs against luck arms (with it,
    /// every bar-failing arm-seed passed 0/40 at EVERY k); k decides whether
    /// "certified" means "beats the ghost". With free unlimited attempts, 6/8
    /// let a bar-passing bud that loses most races to the ghost certify within
    /// 40 attempts (up to 12.5% per attempt, 99.5% within 40); 8/8 cuts that
    /// to <= 0.4% per attempt while buds that win >= 75% of races still pass
    /// 61% of attempts on average (worst 15%, ~7 free attempts).
    uint32 public constant GHOST_WINS_NEEDED = 8;
    /// Blocks between commitGhostTrial and the seed block (WorldLoops/PocketGP 4).
    uint64 public constant GHOST_TRIAL_DELAY = 4;

    // --- wiring -------------------------------------------------------------
    QRaceEngine public immutable engine;
    IWorldRegistryRead public immutable registry;
    ICCPetNFT public immutable petNFT;
    ICampaignBuds public immutable worldCampaign; // may be address(0): no WC-bud sources
    address public immutable deployer;
    IInvertedGhostHook public invertedGhost; // SET-ONCE by the deployer
    ICommunityLoopsHook public loops;        // SET-ONCE by the deployer (community dailies)

    // --- buds ---------------------------------------------------------------
    struct Bud {
        bool exists;
        bool certified;   // passed the world's Trial — frozen forever, a growth node
        bool pending;     // a ghost trial is committed and not yet settled (bud frozen)
        bool fromPet;     // rooted DIRECTLY from a PetNFT pet (a fresh lineage)
        uint32 races;     // lifetime training races in this world
        uint32 trials;    // Trial attempts (seed rotation; ghost attempts counted at commit)
        uint32 walk;      // per-bud training seed base
        uint64 targetBlock; // ghost trial seed block
        uint256 parentCarId; // provenance: the brain this bud was self-crossed from
    }

    mapping(address => mapping(uint32 => Bud[SLOTS])) internal buds;
    /// Per-slot budding generation (bumped on every _bud, never cleared) — the
    /// WorldCampaign idiom for companion trainers keyed on a slot.
    mapping(address => mapping(uint32 => uint32[SLOTS])) public budGeneration;

    /// CUMULATIVE training races per world across every bud and player, never
    /// reset (rebirth/delete keep it) — the curriculum's population cost, used
    /// by the Inverted-Ghost "fewest entry races" leaderboard filter.
    mapping(uint32 => uint32) public worldTrainingRaces;

    uint256 private _lock = 1;

    /// Budding may call an arbitrary poster-chosen ERC20 (the IG fee token) via
    /// InvertedGhost.onBud — no re-entry into the budding paths.
    modifier nonReentrant() {
        if (_lock != 1) revert Reentrant();
        _lock = 2;
        _;
        _lock = 1;
    }

    // --- errors -------------------------------------------------------------
    error BadWorld();
    error OpenWorld();          // open (trial-only) worlds are played through entries
    error GhostWorld();         // entry worlds certify via commitGhostTrial/settleGhostTrial
    error NotGhostWorld();
    error NoGhost();            // the parent open world has no posted ghost (yet)
    error BadSlot();
    error NotYourPet();
    error NoBud();
    error SourceNotCertified();
    error BudIsCertified();
    error BudPending();         // frozen while a ghost trial is pending
    error NoPending();
    error SeedNotReady();
    error TooManyRaces();
    error NoCampaign();
    error NotDeployer();
    error AlreadySet();
    error Reentrant();

    // --- events -------------------------------------------------------------
    event InvertedGhostSet(address ig);
    event LoopsSet(address loops);
    event Budded(
        address indexed player, uint32 indexed worldId, uint8 slot, uint256 carId, uint256 parentCarId, bool rebirth, bool fromPet
    );
    event Deleted(address indexed player, uint32 indexed worldId, uint8 slot);
    event Trained(address indexed player, uint32 indexed worldId, uint8 slot, uint256 rungTrack, uint32 races, uint32 lifetime);
    event Trial(address indexed player, uint32 indexed worldId, uint8 slot, uint32 meanX10, bool certified);
    event GhostTrialCommitted(address indexed player, uint32 indexed worldId, uint8 slot, uint32 attempt, uint64 targetBlock);
    event GhostTrialRearmed(address indexed player, uint32 indexed worldId, uint8 slot, uint64 targetBlock);
    event GhostTrial(
        address indexed player, uint32 indexed worldId, uint8 slot, uint32 attempt, uint32 wins, uint32 meanX10, bool certified
    );

    constructor(
        QRaceEngine _engine,
        IWorldRegistryRead _registry,
        ICCPetNFT _petNFT,
        ICampaignBuds _worldCampaign
    ) {
        engine = _engine;
        registry = _registry;
        petNFT = _petNFT;
        worldCampaign = _worldCampaign;
        deployer = msg.sender;
    }

    /// Wire the Inverted-Ghost layer (set-once; the two contracts reference each
    /// other, so one side must be set after construction). Until set, entry
    /// worlds can be budded and trained but not ghost-trialled.
    function setInvertedGhost(IInvertedGhostHook ig) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (address(invertedGhost) != address(0)) revert AlreadySet();
        invertedGhost = ig;
        emit InvertedGhostSet(address(ig));
    }

    /// Wire the community-dailies layer (set-once, deployer). Until set, every
    /// normal community world buds free.
    function setLoops(ICommunityLoopsHook l) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (address(loops) != address(0)) revert AlreadySet();
        loops = l;
        emit LoopsSet(address(l));
    }

    // ------------------------------------------------------------ world reads
    /// RULES-VERSION SEAM (see header): the world's ModeSpec, read as-is and
    /// applied unconditionally (an all-zero spec is a byte-exact no-op).
    function _mode(uint32 worldId) internal view returns (WorldRegistry.ModeSpec memory m) {
        (, m) = registry.worldModeSpec(worldId);
    }

    /// Reverts NoWorld (registry) for an unknown id; OpenWorld for a trial-only world.
    function _playable(uint32 worldId) internal view returns (uint32 parentWorld) {
        bool open;
        (open, parentWorld) = registry.worldKind(worldId);
        if (open) revert OpenWorld();
    }

    // ------------------------------------------------------------------ buds
    function budCarId(address player, uint32 worldId, uint8 slot) public pure returns (uint256) {
        return uint256(keccak256(abi.encodePacked("CC.bud", player, worldId, slot)));
    }

    /// Root a bud from an owned PetNFT pet. Every playable community world is
    /// rootable (the open environment has no campaign entry-world gate). The pet
    /// brain is only READ (CampaignLib.bud).
    function budFromPet(uint32 worldId, uint8 slot, uint256 petId, uint32 seed) external nonReentrant {
        uint32 parent = _playable(worldId);
        if (petNFT.ownerOf(petId) != msg.sender) revert NotYourPet();
        _bud(worldId, parent, slot, petId, seed, true);
    }

    /// Branch from one of YOUR certified community buds (any community world).
    function budFromBud(uint32 worldId, uint8 slot, uint32 srcWorldId, uint8 srcSlot, uint32 seed)
        external
        nonReentrant
    {
        uint32 parent = _playable(worldId);
        if (srcSlot >= SLOTS) revert BadSlot();
        Bud storage src = buds[msg.sender][srcWorldId][srcSlot];
        if (!src.exists) revert NoBud();
        if (!src.certified) revert SourceNotCertified();
        _bud(worldId, parent, slot, budCarId(msg.sender, srcWorldId, srcSlot), seed, false);
    }

    /// Branch from one of YOUR certified WorldCampaign buds ("a bud certified
    /// elsewhere"): the campaign's growth nodes may root community lineages.
    function budFromCampaignBud(uint32 worldId, uint8 slot, uint32 srcWorldId, uint8 srcSlot, uint32 seed)
        external
        nonReentrant
    {
        uint32 parent = _playable(worldId);
        if (address(worldCampaign) == address(0)) revert NoCampaign();
        (bool exists, bool certified,,, uint256 srcCarId) = worldCampaign.budInfo(msg.sender, srcWorldId, srcSlot);
        if (!exists) revert NoBud();
        if (!certified) revert SourceNotCertified();
        _bud(worldId, parent, slot, srcCarId, seed, false);
    }

    function _bud(uint32 worldId, uint32 parentWorld, uint8 slot, uint256 parentCarId, uint32 seed, bool fromPet)
        internal
    {
        if (slot >= SLOTS) revert BadSlot();
        Bud storage b = buds[msg.sender][worldId][slot];
        if (b.pending) revert BudPending();
        // Community budding is free unless the world's creator chose a fee (see
        // header). Slot/pending checks run BEFORE the hooks so they never depend
        // on the player's allowance.
        // Entry worlds ask the Inverted Ghost first (pot fee while the IG is live
        // and the entry enrolled); anything it does not handle falls to the
        // world's (the entry's own) dailies terms (CommunityLoops).
        bool handled;
        if (parentWorld != 0 && address(invertedGhost) != address(0)) {
            handled = invertedGhost.onBud(worldId, msg.sender);
        }
        if (!handled && address(loops) != address(0)) loops.onBud(worldId, msg.sender);
        budGeneration[msg.sender][worldId][slot]++;
        uint256 childId = budCarId(msg.sender, worldId, slot);
        CampaignLib.bindTo(engine, childId, CampaignLib.rulesOf(_mode(worldId)));
        CampaignLib.bud(engine, parentCarId, childId, seed);
        bool rebirth = b.exists;
        b.exists = true;
        b.certified = false;
        b.fromPet = fromPet;
        b.races = 0;
        b.trials = 0;
        b.walk = seed;
        b.targetBlock = 0;
        b.parentCarId = parentCarId;
        emit Budded(msg.sender, worldId, slot, childId, parentCarId, rebirth, fromPet);
    }

    /// Free a slot (engine weights are abandoned; the next rebirth overwrites).
    function deleteBud(uint32 worldId, uint8 slot) external {
        if (slot >= SLOTS) revert BadSlot();
        Bud storage b = buds[msg.sender][worldId][slot];
        if (!b.exists) revert NoBud();
        if (b.pending) revert BudPending();
        delete buds[msg.sender][worldId][slot];
        emit Deleted(msg.sender, worldId, slot);
    }

    // -------------------------------------------------------------- training
    /// Raise a bud: n training races on rung `rungIdx` of the world (the player
    /// chooses which rung and when to move on — the curriculum lever). The
    /// cooled-eps arc, per-kind alpha and ModeSpec are CampaignLib.trainCfg.
    function train(uint32 worldId, uint8 slot, uint256 rungIdx, uint32 n) external {
        if (n == 0 || n > TRAIN_CAP_PER_TX) revert TooManyRaces();
        if (slot >= SLOTS) revert BadSlot();
        Bud storage b = buds[msg.sender][worldId][slot];
        if (!b.exists) revert NoBud();
        if (b.certified) revert BudIsCertified();
        if (b.pending) revert BudPending();
        (, uint256[] memory rungs,,,,,,) = registry.worldSpec(worldId);
        if (rungIdx >= rungs.length) revert BadWorld();
        uint256 trk = rungs[rungIdx];
        WorldRegistry.ModeSpec memory m = _mode(worldId);

        uint256 id = budCarId(msg.sender, worldId, slot);
        uint8 kind = engine.brainKind(id);
        uint16 v = CampaignLib.rulesOf(m);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 s; s < n; s++) {
            CampaignLib.race(engine, v, msg.sender, ids, trk, CampaignLib.trainCfg(b.races + s, b.walk, kind, m));
        }
        b.races += n;
        worldTrainingRaces[worldId] += n;
        emit Trained(msg.sender, worldId, slot, trk, n, b.races);
    }

    // ----------------------------------------------------------- solo trial
    /// A NORMAL world's certification: TRIAL_RACES solo eval races on the
    /// world's never-trained trial track (weights untouched), seeds rotating per
    /// attempt, scored against the world's bar. Free forever. Entry worlds use
    /// the ghost trial instead (GhostWorld).
    function trial(uint32 worldId, uint8 slot) external returns (uint32 meanX10, bool certified) {
        if (slot >= SLOTS) revert BadSlot();
        Bud storage b = buds[msg.sender][worldId][slot];
        if (!b.exists) revert NoBud();
        if (b.certified) revert BudIsCertified();
        if (_playable(worldId) != 0) revert GhostWorld();
        (,, uint256 trialTrack, uint32 barX10, uint16 dnf, uint16 maxTicks,,) = registry.worldSpec(worldId);
        WorldRegistry.ModeSpec memory m = _mode(worldId);

        uint256 id = budCarId(msg.sender, worldId, slot);
        uint8 kind = engine.brainKind(id);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        uint32 seedBase = uint32(uint256(keccak256(abi.encodePacked("CC.trial", msg.sender, worldId, slot, b.trials))));
        uint32 total;
        for (uint256 r; r < TRIAL_RACES; r++) {
            uint32 seed;
            unchecked {
                seed = seedBase + uint32(r * 977);
            }
            (, bool fin, uint16 steps) = CampaignLib.race(
                engine, CampaignLib.rulesOf(m), msg.sender, ids, trialTrack, CampaignLib.trialCfg(maxTicks, kind, seed, m)
            );
            total += CampaignLib.raceScore(engine, msg.sender, m, fin, steps, dnf);
        }
        meanX10 = total * 10 / uint32(TRIAL_RACES);
        b.trials++;
        certified = CampaignLib.passesBar(m, meanX10, barX10);
        if (certified) b.certified = true;
        emit Trial(msg.sender, worldId, slot, meanX10, certified);
    }

    // ----------------------------------------------------------- ghost trial
    /// COMMIT a ghost trial for an ENTRY world's bud: counts the attempt, fixes a
    /// future seed block, and freezes the bud (no train / delete / rebirth) until
    /// settled. No fee — Trials are free forever; the commit costs only gas.
    function commitGhostTrial(uint32 worldId, uint8 slot) external returns (uint32 attempt) {
        if (slot >= SLOTS) revert BadSlot();
        Bud storage b = buds[msg.sender][worldId][slot];
        if (!b.exists) revert NoBud();
        if (b.certified) revert BudIsCertified();
        if (b.pending) revert BudPending();
        uint32 parent = _playable(worldId);
        if (parent == 0) revert NotGhostWorld();
        _ghost(parent); // reverts NoGhost if no challenge posted
        attempt = ++b.trials;
        b.pending = true;
        b.targetBlock = uint64(block.number) + GHOST_TRIAL_DELAY;
        emit GhostTrialCommitted(msg.sender, worldId, slot, attempt, b.targetBlock);
    }

    /// SETTLE a committed ghost trial (permissionless — withholding a settle
    /// gains nothing: the attempt was counted at commit and the bud stays frozen
    /// until settled). TRIAL_RACES eval races on the inherited trial track, per
    /// the posted GhostSpec kind (TIMED TIME_BAR / SCRIPTED: solo, per race vs
    /// the ghost's barTicks; EVENT_COUNT TIME_BAR: solo vs the bar; BRAIN: bud
    /// car 0 vs the frozen ghost car 1). The seed is derived from
    /// blockhash(targetBlock), unknowable when the bud was frozen. Certifies
    /// iff EVERY race finishes within barTicks (TIMED), else iff the mean meets
    /// the world's bar (and, for BRAIN, the bud wins >= GHOST_WINS_NEEDED
    /// no-contact head-to-head races). A certification is reported to
    /// InvertedGhost for scoring.
    /// If the seed block aged out of the 256-block window, re-arms instead.
    function settleGhostTrial(address player, uint32 worldId, uint8 slot)
        external
        returns (bool settled, uint32 wins, uint32 meanX10, bool certified)
    {
        if (slot >= SLOTS) revert BadSlot();
        Bud storage b = buds[player][worldId][slot];
        if (!b.pending) revert NoPending();
        if (block.number <= b.targetBlock) revert SeedNotReady();
        bytes32 bh = blockhash(b.targetBlock);
        if (bh == bytes32(0)) {
            b.targetBlock = uint64(block.number) + GHOST_TRIAL_DELAY;
            emit GhostTrialRearmed(player, worldId, slot, b.targetBlock);
            return (false, 0, 0, false);
        }
        bool headToHead;
        bool timed;
        (wins, meanX10, headToHead, timed) = _runGhostTrial(player, worldId, slot, b.trials, bh);
        settled = true;
        b.pending = false;
        if (timed) {
            // multiple of best time, PER RACE: every race within barTicks
            certified = wins == TRIAL_RACES;
        } else {
            (,,, uint32 barX10,,,,) = registry.worldSpec(worldId);
            certified = CampaignLib.passesBar(_mode(worldId), meanX10, barX10);
            if (headToHead) certified = certified && wins >= GHOST_WINS_NEEDED;
        }
        if (certified) b.certified = true;
        emit GhostTrial(player, worldId, slot, b.trials, wins, meanX10, certified);
        if (certified) {
            invertedGhost.onCertified(worldId, player, slot, b.races, worldTrainingRaces[worldId], b.trials, b.fromPet);
        }
    }

    /// Per-trial context, held in memory (keeps the via_ir stack shallow).
    struct GhostRun {
        uint256 trialTrack;
        uint32 barX10;
        uint16 dnf;
        uint16 maxTicks;
        bool headToHead;
        bool anyNN;
        uint32 seedBase;
        uint16 barTicks; // TIMED ghost: per-race time bar (0 = the registered bar)
    }

    /// The ghost trial race, per GhostSpec kind. TIMED (TIME_BAR / SCRIPTED on
    /// a racing world): solo eval races, `wins` = races finished within the
    /// ghost's barTicks (certifies at 8/8). TIME_BAR on EVENT_COUNT: solo,
    /// `wins` = races whose score alone meets the bar (UIs only). BRAIN:
    /// head-to-head vs the frozen clone, `wins` = races the bud ranked first.
    function _runGhostTrial(address player, uint32 worldId, uint8 slot, uint32 attempt, bytes32 bh)
        internal
        returns (uint32 wins, uint32 meanX10, bool headToHead, bool timed)
    {
        GhostRun memory g;
        uint256[] memory ids;
        {
            (, uint32 parent) = registry.worldKind(worldId);
            (uint8 kind, uint256 ghostId, uint16 barTicks) = _ghost(parent);
            g.headToHead = kind == CampaignLib.GHOST_BRAIN;
            g.barTicks = barTicks;
            (,, g.trialTrack, g.barX10, g.dnf, g.maxTicks,,) = registry.worldSpec(worldId);
            ids = new uint256[](g.headToHead ? 2 : 1);
            ids[0] = budCarId(player, worldId, slot);
            g.anyNN = engine.brainKind(ids[0]) != 0;
            if (g.headToHead) {
                ids[1] = ghostId;
                g.anyNN = g.anyNN || engine.brainKind(ghostId) != 0; // BRAIN only (a script is never raced)
            }
            g.seedBase = uint32(uint256(keccak256(abi.encodePacked("CC.ghost", bh, player, worldId, slot, attempt))));
        }
        WorldRegistry.ModeSpec memory m = _mode(worldId);
        uint32 total;
        for (uint256 r; r < TRIAL_RACES; r++) {
            (bool won, uint32 sc) = _ghostRace(player, ids, g, m, r);
            if (won) wins++;
            total += sc;
        }
        meanX10 = total * 10 / uint32(TRIAL_RACES);
        headToHead = g.headToHead;
        timed = g.barTicks != 0;
    }

    /// One ghost-trial race. `won`: BRAIN = the bud ranked first; TIMED = it
    /// finished within barTicks; EVENT_COUNT TIME_BAR = this race's score alone
    /// meets the bar (informational — certification is on the mean).
    function _ghostRace(
        address player,
        uint256[] memory ids,
        GhostRun memory g,
        WorldRegistry.ModeSpec memory m,
        uint256 r
    ) internal returns (bool won, uint32 sc) {
        uint32 seed;
        unchecked {
            seed = g.seedBase + uint32(r * 977);
        }
        QRaceEngine.RaceCfg memory cfg = g.headToHead
            ? CampaignLib.ghostTrialCfg(g.maxTicks, g.anyNN, seed, m)
            : CampaignLib.trialCfg(g.maxTicks, g.anyNN ? 1 : 0, seed, m);
        (uint8 rank, bool fin, uint16 steps) = CampaignLib.race(engine, CampaignLib.rulesOf(m), player, ids, g.trialTrack, cfg);
        sc = CampaignLib.raceScore(engine, player, m, fin, steps, g.dnf);
        if (g.headToHead) won = rank == 0;
        else if (g.barTicks != 0) won = fin && steps <= g.barTicks;
        else won = CampaignLib.passesBar(m, sc * 10, g.barX10);
    }

    function _ghost(uint32 openWorldId) internal view returns (uint8 kind, uint256 ghostCarId, uint16 barTicks) {
        if (address(invertedGhost) == address(0)) revert NoGhost();
        bool posted;
        (posted, kind, ghostCarId, barTicks) = invertedGhost.ghostTrialOf(openWorldId);
        if (!posted) revert NoGhost();
    }

    // ----------------------------------------------------------------- views
    /// Same shape as WorldCampaign.budInfo, so WorldLoops-style companions and
    /// InvertedGhost (ghost sourcing) can read community buds with one interface.
    function budInfo(address player, uint32 worldId, uint8 slot)
        external
        view
        returns (bool exists, bool certified, uint32 races, uint32 trials, uint256 carId)
    {
        Bud storage b = buds[player][worldId][slot];
        return (b.exists, b.certified, b.races, b.trials, budCarId(player, worldId, slot));
    }

    function budDetail(address player, uint32 worldId, uint8 slot)
        external
        view
        returns (bool pending, bool fromPet, uint64 targetBlock, uint256 parentCarId, uint32 generation)
    {
        Bud storage b = buds[player][worldId][slot];
        return (b.pending, b.fromPet, b.targetBlock, b.parentCarId, budGeneration[player][worldId][slot]);
    }
}
