// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {QRaceEngine} from "./QRaceEngine.sol";
import {WorldRegistry, ModeSpecLib, ModeCfgLib, MS_WIN_EVENT_COUNT, MS_EV_DELIVER} from "./WorldRegistry.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {CampaignLib} from "./CampaignLib.sol";

interface IPetNFTView {
    function ownerOf(uint256 tokenId) external view returns (address);
}

/// @title WorldCampaign — the evolution tree (stake, bud, raise, Trial)
/// @notice The campaign's branching-lineage mechanism (owner rulings
///         2026-09-04, research/evolution-tree.md): a player stakes a pet
///         against a world and buds up to 9 versions of it — asexual
///         self-cross via breedBrains(parent, parent, ...) — then raises
///         each bud through that world's rung curriculum and certifies it
///         at the world's TRIAL: 8 eval races on a never-trained track.
///         Certified buds are growth nodes (they can root buds in further
///         worlds); uncertified conquerors are leaves. Slots support
///         delete-and-rebirth: budding is unlimited, SAVING is scarce.
///
/// "Trial", not "Ghost": the game fiction calls this the world's Ghost
/// boss, but "Ghost" is already two unrelated systems in this codebase
/// (PocketGP.GHOST_ID wager opponent; GhostPack the molting boss), so the
/// certification check uses a distinct code name.
///
/// EVERY CONSTANT HERE IS MEASURED, not guessed (research/
/// neural-brain-v1.md findings #17-#21, ProductRaceSim.t.sol):
///   - MUTATE_PCT 15: self-branch inheritance is ~lossless across
///     mutatePct 0..30 (28/28 branches in the parent's strong band,
///     finding #20). inheritPct 100 — the GhostPack clone pattern, not
///     Breeding.sol's 40: a bud must not start handicapped.
///   - TRIAL: 8 races at eps 4 (production nerves), mean*10 <= 650.
///     First calibrated at 750 on fixed seeds (finding #21); the
///     GRIND measurement (finding #32, 40 rotating-seed attempts)
///     found a luck tail — memorizers pass 750 4/40 but 650 0/40
///     while generalizers stay 40/40 (ceiling 620, memorizer floor
///     695). 650 restores zero overlap under adversarial grinding.
///     Trials are eval-only (never mutate weights); attempts are free
///     beyond gas, so the bar must be grind-proof.
///   - Certified buds can never train again: every post-certification
///     TD regime destroys the certified property (finding #19, seven
///     regimes measured). Training is youth-only, per bud.
///   - NN alpha 6_250 (finding #12: 12_500 is churn-dominant at Q8.8);
///     tabular keeps the engine-default 100_000.
///   - SLOTS 9 (owner ruling): rebirth into an occupied slot overwrites
///     it — the sphere never runs dry.
contract WorldCampaign {
    // --- measured constants -------------------------------------------------
    uint8 public constant MUTATE_PCT = 15;
    uint256 public constant TRIAL_RACES = 8;
    uint8 public constant TRIAL_EPS = 4;
    uint32 public constant TRIAL_BAR_X10 = 650;
    uint256 public constant SLOTS = 9;
    uint32 public constant NN_ALPHA_PPM = 6_250;
    uint32 public constant TABULAR_ALPHA_PPM = 100_000;
    uint32 public constant TRAIN_CAP_PER_TX = 16;

    /// Every BUDDING costs 1 USDC (owner rulings 2026-09-05 + 2026-09-27: the
    /// CDT fees became the same nominal USDC, 6 decimals) — a straight
    /// transferFrom to the q-racing Treasury (src/Treasury.sol; PocketGP hatch
    /// 3 USDC, Genesis 3 USDC, Breeding 2 USDC). Collected on EVERY _bud path:
    /// budFromPet, budFromBud, AND rebirth (rebirth IS a budding). Trials stay
    /// FREE FOREVER (owner ruling 2026-09-27 #5; eval only, never a mint), and
    /// training / delete are free too — the world "stake" costs nothing beyond
    /// this bud fee.
    uint256 public constant BUD_FEE = 1e6;

    // --- wiring / auth ------------------------------------------------------
    QRaceEngine public immutable engine;
    IPetNFTView public immutable petNFT;
    IERC20 public immutable usdc;
    address public immutable treasury;
    address public owner;

    // --- worlds --------------------------------------------------------------
    struct World {
        uint256[] rungTracks; // ordered curriculum rungs (the trained content)
        uint256 trialTrack;   // NEVER in rungTracks — certification is transfer
        bool rootable;        // true: players may root buds from owned PetNFT pets
        bool live;
        // per-world Trial protocol: the 750/100 defaults are calibrated
        // for 6-8 junction tracks (finding #21); longer worlds need a
        // bigger tick budget and a DNF sentinel above their finish-step
        // count, or finishing would score worse than a DNF.
        uint32 trialBarX10;
        uint16 trialDnf;
        uint16 trialMaxTicks; // 0 = engine default
        // L2 step 4: the world's creator game-mode (all-zero for a world registered
        // via registerWorld/registerWorldFull == FINISH_ORDER racing, byte-exact
        // legacy). Set only by registerWorldMode; applied to every train/trial cfg
        // via ModeCfgLib.applyMode (a zero spec is a no-op, so W1-W4 stay byte-exact).
        WorldRegistry.ModeSpec mode;
    }

    uint32 public worldCount;
    mapping(uint32 => World) internal worlds;

    // --- buds ----------------------------------------------------------------
    struct Bud {
        bool exists;
        bool certified; // beat the Trial — frozen forever, a growth node
        uint32 races;   // lifetime training races (drives the cooled eps arc)
        uint32 trials;  // Trial attempts (rotates eval seeds per attempt)
        uint32 walk;    // per-bud training seed base
    }

    // player => worldId => slot => bud. Nested-by-bucket idiom per PocketGP.
    mapping(address => mapping(uint32 => Bud[SLOTS])) internal buds;

    /// Per-slot BUDDING GENERATION: bumped on every _bud (first bud, rebirth,
    /// re-bud after delete) and NEVER cleared, so companion trainers keyed on
    /// the slot (MirrorChapter's M5 flash-card counters) can tell a reborn bud
    /// from the one they trained — rebirth is the product's RE-IMPRINT
    /// (movement-curriculum.md M5: "re-imprint on non-readers").
    mapping(address => mapping(uint32 => uint32[SLOTS])) public budGeneration;

    error NotOwner();
    error BadWorld();
    error BadSlot();
    error NotYourPet();
    error NoBud();
    error SourceNotCertified();
    error BudIsCertified(); // the plasticity law: certified = frozen
    error TooManyRaces();

    event WorldRegistered(uint32 indexed worldId, uint256 rungs, uint256 trialTrack, bool rootable);
    event Budded(address indexed player, uint32 indexed worldId, uint8 slot, uint256 carId, uint256 parentCarId, bool rebirth);
    event Deleted(address indexed player, uint32 indexed worldId, uint8 slot);
    event Trained(address indexed player, uint32 indexed worldId, uint8 slot, uint256 rungTrack, uint32 races, uint32 lifetime);
    event Trial(address indexed player, uint32 indexed worldId, uint8 slot, uint32 meanX10, bool certified);

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(QRaceEngine _engine, IPetNFTView _petNFT, IERC20 _usdc, address _treasury) {
        engine = _engine;
        petNFT = _petNFT;
        usdc = _usdc;
        treasury = _treasury;
        owner = msg.sender;
    }

    // ---------------------------------------------------------------- worlds
    /// The trial track must not appear among the rungs — certification is
    /// TRANSFER to never-trained content by construction.
    /// Convenience registration with the finding-#21 defaults (6-8J worlds).
    function registerWorld(uint256[] calldata rungTracks, uint256 trialTrack, bool rootable)
        external
        onlyOwner
        returns (uint32 worldId)
    {
        return _register(rungTracks, trialTrack, rootable, TRIAL_BAR_X10, 100, 0);
    }

    /// Full registration: per-world Trial bar, DNF sentinel, and tick
    /// budget (trialDnf must exceed the track's finish-step count or
    /// finishing scores worse than a DNF).
    function registerWorldFull(
        uint256[] calldata rungTracks,
        uint256 trialTrack,
        bool rootable,
        uint32 trialBarX10,
        uint16 trialDnf,
        uint16 trialMaxTicks
    ) external onlyOwner returns (uint32 worldId) {
        return _register(rungTracks, trialTrack, rootable, trialBarX10, trialDnf, trialMaxTicks);
    }

    /// L2 step 4: register a world WITH a creator ModeSpec (arms ELIMINATION /
    /// EVENT_COUNT / the CARRY verb). `m` is validated by the SAME law-of-verbs gate
    /// WorldRegistry uses (ModeSpecLib.validate — one shared source, no drift) and
    /// then frozen against the world (no setter; a re-register mints a new world).
    /// `trialMaxTicks` is the tick budget the trial runs at and the budget the mode
    /// gate validates against — an EVENT_COUNT world therefore requires a nonzero
    /// trialMaxTicks (0 == engine default is rejected for EVENT_COUNT by construction).
    /// The mode is applied to every train() and trial() RaceCfg via ModeCfgLib; a
    /// zero spec is a no-op, so plain worlds stay byte-exact legacy racing.
    function registerWorldMode(
        uint256[] calldata rungTracks,
        uint256 trialTrack,
        bool rootable,
        uint32 trialBarX10,
        uint16 trialDnf,
        uint16 trialMaxTicks,
        WorldRegistry.ModeSpec calldata m
    ) external onlyOwner returns (uint32 worldId) {
        ModeSpecLib.validate(m, trialMaxTicks);
        // RULES PIN: a pinned version must exist in the engine (0/1 = v1).
        if (m.rulesVersion > 1) engine.rulesModule(m.rulesVersion);
        worldId = _register(rungTracks, trialTrack, rootable, trialBarX10, trialDnf, trialMaxTicks);
        worlds[worldId].mode = m; // frozen creator mode (incl. the rules pin)
    }

    function _register(
        uint256[] calldata rungTracks,
        uint256 trialTrack,
        bool rootable,
        uint32 trialBarX10,
        uint16 trialDnf,
        uint16 trialMaxTicks
    ) internal returns (uint32 worldId) {
        if (trialDnf == 0 || trialBarX10 == 0) revert BadWorld();
        for (uint256 i; i < rungTracks.length; i++) {
            if (rungTracks[i] == trialTrack) revert BadWorld();
        }
        worldId = ++worldCount;
        World storage w = worlds[worldId];
        w.rungTracks = rungTracks;
        w.trialTrack = trialTrack;
        w.rootable = rootable;
        w.live = true;
        w.trialBarX10 = trialBarX10;
        w.trialDnf = trialDnf;
        w.trialMaxTicks = trialMaxTicks;
        emit WorldRegistered(worldId, rungTracks.length, trialTrack, rootable);
    }

    // ------------------------------------------------------------------ buds
    /// Synthetic engine carId for a bud: keccak-derived, disjoint by
    /// construction (2^-224) from PetNFT's sequential token ids, the
    /// GHOST_BASE family, and tier rival ids — the engine brain space is
    /// one global namespace shared by every caller contract.
    function budCarId(address player, uint32 worldId, uint8 slot) public pure returns (uint256) {
        return uint256(keccak256(abi.encodePacked("WC.bud", player, worldId, slot)));
    }

    /// Root a bud from an owned PetNFT pet (rootable worlds only — the
    /// campaign's entry world). Budding into an occupied slot is REBIRTH:
    /// the old bud is overwritten wholesale.
    function budFromPet(uint32 worldId, uint8 slot, uint256 petId, uint32 seed) external {
        if (petNFT.ownerOf(petId) != msg.sender) revert NotYourPet();
        World storage w = worlds[worldId];
        if (!w.live || !w.rootable) revert BadWorld();
        _bud(worldId, slot, petId, seed);
    }

    /// Branch the tree: bud from one of YOUR certified buds (any world).
    /// This is the "evolution flows through Trials" rule — uncertified
    /// conquerors are leaves and cannot bear children (finding #20: gen3
    /// from a mere conqueror has no bloodline advantage).
    function budFromBud(uint32 worldId, uint8 slot, uint32 srcWorldId, uint8 srcSlot, uint32 seed)
        external
    {
        if (!worlds[worldId].live) revert BadWorld();
        if (srcSlot >= SLOTS) revert BadSlot();
        Bud storage src = buds[msg.sender][srcWorldId][srcSlot];
        if (!src.exists) revert NoBud();
        if (!src.certified) revert SourceNotCertified();
        _bud(worldId, slot, budCarId(msg.sender, srcWorldId, srcSlot), seed);
    }

    function _bud(uint32 worldId, uint8 slot, uint256 parentCarId, uint32 seed) internal {
        if (slot >= SLOTS) revert BadSlot();
        // Every budding costs 1 USDC (see BUD_FEE). Collected here so ALL
        // three paths pay it: budFromPet, budFromBud, and rebirth (a bud into an
        // occupied slot re-enters _bud). The slot-bounds check runs FIRST so a
        // BadSlot revert never depends on the buyer's USDC allowance.
        require(usdc.transferFrom(msg.sender, treasury, BUD_FEE), "usdc");
        budGeneration[msg.sender][worldId][slot]++;
        uint256 childId = budCarId(msg.sender, worldId, slot);
        // RULES PIN: bind the (fresh) bud to the world's rules version before
        // its brain is written (no-op for v1 worlds and on rebirth).
        CampaignLib.bindTo(engine, childId, CampaignLib.rulesOf(worlds[worldId].mode));
        uint8 kind = engine.brainKind(parentCarId);
        // align the child's kind with the parent (breedBrains requires it;
        // rebirth may flip kind if the new parent differs from the old one)
        engine.setBrainKind(childId, kind, seed);
        // asexual bud: self-cross + mutation, full inheritance
        engine.breedBrains(parentCarId, parentCarId, childId, seed, MUTATE_PCT, 100);
        Bud storage b = buds[msg.sender][worldId][slot];
        bool rebirth = b.exists;
        b.exists = true;
        b.certified = false;
        b.races = 0;
        b.trials = 0;
        b.walk = seed;
        emit Budded(msg.sender, worldId, slot, childId, parentCarId, rebirth);
    }

    /// Free a slot without rebirthing. The engine-side weights are simply
    /// abandoned (the next rebirth into this slot overwrites them).
    function deleteBud(uint32 worldId, uint8 slot) external {
        if (slot >= SLOTS) revert BadSlot();
        Bud storage b = buds[msg.sender][worldId][slot];
        if (!b.exists) revert NoBud();
        delete buds[msg.sender][worldId][slot];
        emit Deleted(msg.sender, worldId, slot);
    }

    // -------------------------------------------------------------- training
    /// Raise a bud: n training races on one of the world's rung tracks —
    /// the player chooses WHICH rung and WHEN to move on (the curriculum
    /// lever, research/training-levers.md). Epsilon follows the measured
    /// GRR cooling arc from the bud's lifetime races (90% -> 15% floor);
    /// alpha is per-kind. Certified buds can never train (finding #19).
    function train(uint32 worldId, uint8 slot, uint256 rungIdx, uint32 n) external {
        if (n == 0 || n > TRAIN_CAP_PER_TX) revert TooManyRaces();
        if (slot >= SLOTS) revert BadSlot();
        Bud storage b = buds[msg.sender][worldId][slot];
        if (!b.exists) revert NoBud();
        if (b.certified) revert BudIsCertified();
        World storage w = worlds[worldId];
        if (rungIdx >= w.rungTracks.length) revert BadWorld();
        uint256 trk = w.rungTracks[rungIdx];

        uint256 id = budCarId(msg.sender, worldId, slot);
        uint8 kind = engine.brainKind(id);
        uint16 v = CampaignLib.rulesOf(w.mode);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 s; s < n; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            // GRR cooling: drop = races*8/10, floor 15 (the measured arc)
            uint256 drop = uint256(b.races + s) * 8 / 10;
            cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.alphaPpm = kind == 0 ? TABULAR_ALPHA_PPM : NN_ALPHA_PPM;
            cfg.nnExtInputs = kind != 0;
            unchecked {
                cfg.seed = b.walk + (b.races + s) * 137;
            }
            // L2 step 4: apply the world's creator mode (zero spec == no-op, so a
            // plain FINISH_ORDER world trains byte-exact legacy).
            cfg = ModeCfgLib.applyMode(cfg, w.mode);
            CampaignLib.race(engine, v, msg.sender, ids, trk, cfg);
        }
        b.races += n;
        emit Trained(msg.sender, worldId, slot, trk, n, b.races);
    }

    // ----------------------------------------------------------------- trial
    /// The world's certification: TRIAL_RACES eval races (never training —
    /// weights are untouched) on the world's never-trained trial track at
    /// production nerves. mean*10 <= 750 certifies the bud forever.
    /// Seeds rotate per attempt so each Trial is a fresh draw.
    function trial(uint32 worldId, uint8 slot) external returns (uint32 meanX10, bool certified) {
        if (slot >= SLOTS) revert BadSlot();
        Bud storage b = buds[msg.sender][worldId][slot];
        if (!b.exists) revert NoBud();
        World storage w = worlds[worldId];
        if (!w.live) revert BadWorld();

        uint256 id = budCarId(msg.sender, worldId, slot);
        uint8 kind = engine.brainKind(id);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        // L2 step 4: an EVENT_COUNT world certifies on DELIVERIES (score-more-is-
        // better), so the per-race score and the bar comparison INVERT vs a finish-
        // time racing world. All other win conditions keep the exact legacy path.
        bool eventCount = w.mode.winCondition == MS_WIN_EVENT_COUNT;
        uint32 total;
        uint32 seedBase;
        unchecked {
            seedBase = uint32(uint256(keccak256(abi.encodePacked("WC.trial", msg.sender, worldId, slot, b.trials))));
        }
        for (uint256 r; r < TRIAL_RACES; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](1);
            cfg.raceEps[0] = TRIAL_EPS;
            cfg.maxTicks = w.trialMaxTicks;
            cfg.nnExtInputs = kind != 0;
            unchecked {
                cfg.seed = seedBase + uint32(r * 977);
            }
            cfg = ModeCfgLib.applyMode(cfg, w.mode);
            (, bool fin, uint16 steps) =
                CampaignLib.race(engine, CampaignLib.rulesOf(w.mode), msg.sender, ids, w.trialTrack, cfg);
            if (eventCount) {
                total += eventTally(engine, msg.sender, w.mode.winEventClass);
            } else {
                total += fin ? steps : w.trialDnf;
            }
        }
        meanX10 = total * 10 / uint32(TRIAL_RACES);
        b.trials++;
        // EVENT_COUNT: deliveries >= bar; racing: finish-time mean <= bar.
        certified = eventCount ? (meanX10 >= w.trialBarX10) : (meanX10 <= w.trialBarX10);
        if (certified) b.certified = true;
        emit Trial(msg.sender, worldId, slot, meanX10, certified);
    }

    // ----------------------------------------------------------------- views
    function worldInfo(uint32 worldId)
        external
        view
        returns (
            uint256[] memory rungTracks,
            uint256 trialTrack,
            bool rootable,
            bool live,
            uint32 trialBarX10,
            uint16 trialDnf,
            uint16 trialMaxTicks
        )
    {
        World storage w = worlds[worldId];
        return (w.rungTracks, w.trialTrack, w.rootable, w.live, w.trialBarX10, w.trialDnf, w.trialMaxTicks);
    }

    /// L2 step 4 follow-on: the world's frozen creator ModeSpec (all-zero for a
    /// plain racing world registered via registerWorld/registerWorldFull).
    /// Read by WorldLoops — its mode-aware daily applies this via
    /// ModeCfgLib.applyMode exactly as train()/trial() do, and its wagered-ghost
    /// registration refuses non-FINISH_ORDER worlds off this view (racing-only
    /// wagered ghosts at launch, campaign-launch-runbook.md).
    function worldMode(uint32 worldId) external view returns (WorldRegistry.ModeSpec memory) {
        return worlds[worldId].mode;
    }

    /// The rules-module version the world's races run under (1 unless pinned
    /// via registerWorldMode's ModeSpec.rulesVersion). Read by MirrorChapter
    /// and WorldLoops so every race of a world's buds runs its pinned version.
    function worldRules(uint32 worldId) external view returns (uint16) {
        return CampaignLib.rulesOf(worlds[worldId].mode);
    }

    function budInfo(address player, uint32 worldId, uint8 slot)
        external
        view
        returns (bool exists, bool certified, uint32 races, uint32 trials, uint256 carId)
    {
        Bud storage b = buds[player][worldId][slot];
        return (b.exists, b.certified, b.races, b.trials, budCarId(player, worldId, slot));
    }
}

/// The bud car's (ids[0]) tally of a world's EVENT_COUNT class for the caller's
/// last race: EV_DELIVER via the CARRY readout (W5 Delivery), anything else
/// (EV_HARVEST — the co-op farming world) via the harvest readout. Both return
/// an empty array when the race did not arm that mechanic (-> 0). Shared by
/// WorldCampaign.trial and WorldLoops.claimDaily so the two cannot drift.
function eventTally(QRaceEngine engine, address runner, uint8 eventClass) view returns (uint32) {
    if (eventClass == MS_EV_DELIVER) {
        (, uint16[] memory dv) = engine.getLastRaceCarry(runner);
        return dv.length != 0 ? uint32(dv[0]) : 0;
    }
    uint16[] memory hv = engine.getLastRaceHarvest(runner);
    return hv.length != 0 ? uint32(hv[0]) : 0;
}
