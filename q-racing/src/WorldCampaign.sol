// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {QRaceEngine} from "./QRaceEngine.sol";
import {WorldRegistry, ModeSpecLib, ModeCfgLib, MS_WIN_EVENT_COUNT, MS_EV_DELIVER} from "./WorldRegistry.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {CampaignLib} from "./CampaignLib.sol";
import {CurriculumLib} from "./CurriculumLib.sol";
import {TrackManager} from "./TrackManager.sol";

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
///
/// THE PROBE-GATED CURRICULUM (owner rulings 2026-09-30, research/campaign-
/// trials.md §3-§6; opt-in per world via setCurriculum / setTrialPool /
/// setBrainSpec, every legacy world byte-exact): rungs graduate on eval-only
/// PROBES of fresh family draws (scored per race against a multiple of each
/// draw's own optimal time, plus review races over the graduated rungs);
/// graduated rungs are locked; later rungs rehearse graduated ones 1 in 4 at
/// half alpha; the pooled Trial scores fresh family draws the same way. Verb
/// worlds PROMOTE the budded NN to kind 3 and train only the verb head. All
/// gate constants are MEASURED on a byte-exact engine twin (3 starter lines x
/// 180 seeds) and pinned by test/WorldCampaignGate.t.sol.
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
    /// THE STOP RULE (2026-10-02, design-vs-implementation audit #4): on a gated
    /// world a rung trains at most PROBE_DUE races between probes of it — the
    /// measured player protocol (train 16, probe) made mandatory, so a rung can
    /// never be trained more than 16 races past the probe that would lock it.
    uint16 public constant PROBE_DUE = 16;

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
        // ---- PROBE-GATED CURRICULUM (owner ruling 2026-09-30; set-once via
        // setCurriculum / setTrialPool / setBrainSpec — all zero == the legacy
        // world: any rung, any count, the single-track mean Trial, kind inherited).
        Gate gate;
        uint16 trialMultBps; // pooled Trial: per-race bar = ceil(opt * mult / 1e4)
        uint8 trialNeed;     // pooled Trial: races within their bar to certify
        uint8 promoteTo;     // bud brains below this NN kind are PROMOTED into it (3 = strafe-fire/JUMP heads)
        uint16 trainMask;    // nnTrainMask for kind >= 3 training (head-only: 0x0F0 fire, 0x100 JUMP)
        // ---- CUMULATIVE SKILL (owner ruling 2026-10-02 #3, research/campaign-
        // trials.md §9.3/§10; set-once via setRetention, zero == off):
        uint8 priorEvery;    // 1 training race in N replays a LINEAGE world's lesson track
        uint8 retainRaces;   // retain(): races over a lineage world's probe pools; the Trial needs every lineage world retained
        uint64 sources;      // budFromBud: allowed source worlds (bit w); 0 == any certified source (owner-settable)
    }

    /// The curriculum gate (research/campaign-trials.md §4, MEASURED on the
    /// byte-exact engine twin — 3 starter lines x 60 seeds):
    ///   - a rung GRADUATES on a PROBE: eval-only races (no learning) on FRESH
    ///     draws from the rung's track family (its probe pool — never a trained
    ///     track, tile-checked), each scored against a multiple of that draw's
    ///     own time-optimal finish; every race must be within its bar;
    ///   - the probe also REVIEWS the graduated rungs (reviewRaces spread over
    ///     their pools) — a bud cannot graduate while it has forgotten an
    ///     earlier lesson;
    ///   - a graduated rung is LOCKED against training (stop before
    ///     overfitting); a rung trains only once its prerequisites graduated;
    ///   - training on a later rung REHEARSES the graduated rungs: 1 race in
    ///     `rehearseEvery` (round-robin) runs on a graduated rung's track;
    ///   - once any rung graduated, NN training runs at alphaAfterPpm (half the
    ///     youth alpha): the measured anti-forgetting set is rehearsal 1-in-4 +
    ///     review + the halved alpha (without rehearsal the curriculum
    ///     graduates 35-85% of buds; with it 95-97%).
    struct Gate {
        uint8 probeRaces;     // current-rung probe races (0 == ungated world)
        uint8 reviewRaces;    // review races over the graduated rungs' pools
        uint8 probeEps;       // probe nerves (0 == greedy: the policy itself)
        uint8 rehearseEvery;  // 1 training race in N rehearses a graduated rung (0 == off)
        uint16 probeMultBps;  // per-race probe bar multiple of the draw's optimal time
        uint32 alphaAfterPpm; // NN alpha once a rung graduated (0 == NN_ALPHA_PPM)
    }

    uint32 public worldCount;
    mapping(uint32 => World) internal worlds;
    /// worldId => rung => probe pool (packed trackId << 16 | optimalTicks)
    mapping(uint32 => mapping(uint256 => uint256[])) internal probePool;
    /// worldId => per-rung prerequisite masks (empty == linear: rung i needs 0..i-1)
    mapping(uint32 => uint64[]) internal prereqs;
    /// worldId => pooled Trial draws (packed trackId << 16 | optimalTicks)
    mapping(uint32 => uint256[]) internal trialPool;

    // --- buds ----------------------------------------------------------------
    struct Bud {
        bool exists;
        bool certified; // beat the Trial — frozen forever, a growth node
        uint32 races;   // lifetime training races (drives the cooled eps arc)
        uint32 trials;  // Trial attempts (rotates eval seeds per attempt)
        uint32 walk;    // per-bud training seed base
        uint64 graduated; // gated worlds: bit i == rung i passed its probe (locked)
        uint32 probes;    // probe + retain attempts (rotates draws per attempt)
        uint64 lineage;   // gated worlds this bud's budFromBud chain certified (bit w)
        uint64 retained;  // lineage worlds this bud passed retain() on (after every rung graduated)
        uint16 sinceProbe; // gated worlds: races on lastRung since its last probe (the stop rule)
        uint8 lastRung;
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
    error NotGated();
    error AlreadySet();
    error RungLocked();     // a prerequisite rung has not graduated yet
    error RungGraduated();  // graduated rungs never train again (stop before overfitting)
    error TrialLocked();    // gated world: a rung has not graduated or a lineage world is not retained
    error ProbeDue();       // the stop rule: PROBE_DUE races on a rung since its last probe
    error SourceNotAllowed(); // budFromBud: the world does not accept buds of that source world

    event WorldRegistered(uint32 indexed worldId, uint256 rungs, uint256 trialTrack, bool rootable);
    event Budded(address indexed player, uint32 indexed worldId, uint8 slot, uint256 carId, uint256 parentCarId, bool rebirth);
    event Deleted(address indexed player, uint32 indexed worldId, uint8 slot);
    event Trained(address indexed player, uint32 indexed worldId, uint8 slot, uint256 rungTrack, uint32 races, uint32 lifetime);
    event Trial(address indexed player, uint32 indexed worldId, uint8 slot, uint32 meanX10, bool certified);
    /// steps[i] 0 == DNF; bars[i] = the race's bar (ceil(draw optimal * mult)).
    event Probe(
        address indexed player,
        uint32 indexed worldId,
        uint8 slot,
        uint256 rung,
        bool passed,
        bool graduated,
        uint16[] steps,
        uint16[] bars
    );
    /// retain(): a lineage world's fresh-draw check (steps 0 == DNF / over the bar).
    event Retain(
        address indexed player,
        uint32 indexed worldId,
        uint8 slot,
        uint32 priorWorld,
        bool passed,
        bool recorded,
        uint16[] steps,
        uint16[] bars
    );
    event CurriculumSet(uint32 indexed worldId, uint256 rungs, uint8 probeRaces, uint8 reviewRaces);
    event TrialPoolSet(uint32 indexed worldId, uint256 draws, uint16 multBps, uint8 need);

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
        // "never a rung" by TILES, not ids (research/campaign-trials.md §2.1: W2's
        // old Trial was a byte-identical re-draw of two rungs under another id).
        CurriculumLib.requireUnseen(_tm(), trialTrack, CurriculumLib.tileHashes(_tm(), rungTracks));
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

    function _tm() internal view returns (TrackManager) {
        return engine.trackManager();
    }

    // ------------------------------------------------------- curriculum gate
    /// Arm the PROBE-GATED CURRICULUM on a world (set once, owner). `pools[i]`
    /// is rung i's probe pool: fresh draws from the rung's track family — each
    /// tile-checked against every rung track (a probe never re-runs trained
    /// content) and packed with its time-optimal finish (CurriculumLib, on
    /// chain). `rungPrereqs[i]` is the mask of rungs that must graduate before
    /// rung i trains (each may name only EARLIER rungs); empty == linear.
    function setCurriculum(
        uint32 worldId,
        uint256[][] calldata pools,
        uint64[] calldata rungPrereqs,
        Gate calldata g
    ) external onlyOwner {
        World storage w = worlds[worldId];
        uint256 n = w.rungTracks.length;
        if (!w.live || n == 0 || n > 64 || pools.length != n) revert BadWorld();
        if (w.gate.probeRaces != 0) revert AlreadySet();
        bool ev = w.mode.winCondition == MS_WIN_EVENT_COUNT;
        // racing: probeMultBps = the per-race multiple of the draw's optimal time;
        // EVENT_COUNT (W5/W6): probeMultBps = the per-race minimum event count
        if (g.probeRaces == 0 || g.probeRaces > 16 || g.reviewRaces > 16 || g.probeMultBps < (ev ? 1 : 10_000)) {
            revert BadWorld();
        }
        if (rungPrereqs.length != 0) {
            if (rungPrereqs.length != n) revert BadWorld();
            for (uint256 i; i < n; i++) {
                if (rungPrereqs[i] >> i != 0) revert BadWorld(); // earlier rungs only (a DAG by index)
            }
            prereqs[worldId] = rungPrereqs;
        }
        TrackManager tm = _tm();
        bytes32[] memory trained = CurriculumLib.tileHashes(tm, w.rungTracks);
        for (uint256 i; i < n; i++) {
            if (pools[i].length == 0) revert BadWorld();
            CurriculumLib.storePool(probePool[worldId][i], tm, pools[i], trained, ev);
        }
        w.gate = g;
        emit CurriculumSet(worldId, n, g.probeRaces, g.reviewRaces);
    }

    /// The POOLED Trial (set once, owner): each attempt races TRIAL_RACES fresh
    /// draws from `tracks` (rotating per attempt), each scored against
    /// ceil(its optimal time * multBps / 1e4); >= `need` within their bar
    /// certifies. Every draw is tile-checked against every rung (certification
    /// is transfer to never-trained content). Replaces the single-track mean
    /// Trial for this world. EVENT_COUNT worlds (W5/W6, 2026-10-03): `multBps`
    /// is the per-race MINIMUM event count (the probe gate's convention) and
    /// the draws are packed without an optimal time.
    function setTrialPool(uint32 worldId, uint256[] calldata tracks, uint16 multBps, uint8 need) external onlyOwner {
        World storage w = worlds[worldId];
        if (!w.live || tracks.length == 0 || tracks.length > 64) revert BadWorld();
        if (trialPool[worldId].length != 0) revert AlreadySet();
        bool ev = w.mode.winCondition == MS_WIN_EVENT_COUNT;
        if (multBps < (ev ? 1 : 10_000) || need == 0 || need > TRIAL_RACES) revert BadWorld();
        TrackManager tm = _tm();
        CurriculumLib.storePool(trialPool[worldId], tm, tracks, CurriculumLib.tileHashes(tm, w.rungTracks), ev);
        w.trialMultBps = multBps;
        w.trialNeed = need;
        emit TrialPoolSet(worldId, tracks.length, multBps, need);
    }

    /// The world's BRAIN SPEC (set once, owner): buds whose parent brain is a
    /// narrower NN kind are PROMOTED to `promoteTo` on budding (QBrainLib
    /// promoteHeads: trunk + movement columns byte-exact, new verb columns 0 —
    /// movement argmax is preserved exactly), and kind >= 3 training runs with
    /// nnTrainMask `trainMask` (head-only: 0x0F0 the strafe-fire columns, 0x100
    /// JUMP) so the world raises its verb without touching driving.
    function setBrainSpec(uint32 worldId, uint8 promoteTo, uint16 trainMask) external onlyOwner {
        World storage w = worlds[worldId];
        if (!w.live || (promoteTo != 0 && promoteTo != 3 && promoteTo != 4)) revert BadWorld();
        if (w.promoteTo != 0 || w.trainMask != 0) revert AlreadySet();
        w.promoteTo = promoteTo;
        w.trainMask = trainMask;
    }

    /// CUMULATIVE SKILL (owner ruling 2026-10-02 #3; set once, owner, gated
    /// worlds only): a bud that branched in from certified stock keeps what its
    /// LINEAGE certified. 1 training race in `priorEvery` replays a lineage
    /// world's lesson tracks (round-robin over every lineage world's rungs; the
    /// in-world rehearsal keeps precedence on a collision), and the Trial
    /// unlocks only once retain() passed on EVERY lineage world: `retainRaces`
    /// races on fresh draws of that world's probe pools within its probe bar.
    /// MEASURED, research/campaign-trials.md §10.
    function setRetention(uint32 worldId, uint8 priorEvery, uint8 retainRaces) external onlyOwner {
        World storage w = worlds[worldId];
        if (w.gate.probeRaces == 0 || retainRaces == 0 || retainRaces > 16) revert BadWorld();
        if (w.retainRaces != 0) revert AlreadySet();
        w.priorEvery = priorEvery;
        w.retainRaces = retainRaces;
    }

    /// Which certified source worlds may bud into `worldId` (bit w; 0 == any).
    /// Owner-settable: skill stacking opens a branch once its lineage is
    /// measured to carry (research/campaign-trials.md §10).
    function setSources(uint32 worldId, uint64 mask) external onlyOwner {
        if (!worlds[worldId].live) revert BadWorld();
        worlds[worldId].sources = mask;
    }

    /// Rung i's prerequisite mask (linear default: every earlier rung).
    function _prereq(uint32 worldId, uint256 i) internal view returns (uint64) {
        uint64[] storage p = prereqs[worldId];
        return p.length == 0 ? uint64((uint256(1) << i) - 1) : p[i];
    }

    /// The k-th (0-based) set bit of `mask`.
    function _kthBit(uint64 mask, uint256 k) internal pure returns (uint256 i) {
        for (;; i++) {
            if ((mask >> i) & 1 == 1) {
                if (k == 0) return i;
                k--;
            }
        }
    }

    function _popcount(uint64 x) internal pure returns (uint256 c) {
        for (; x != 0; x &= x - 1) c++;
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
        _bud(worldId, slot, petId, seed, 0);
    }

    /// Branch the tree: bud from one of YOUR certified buds (any world).
    /// This is the "evolution flows through Trials" rule — uncertified
    /// conquerors are leaves and cannot bear children (finding #20: gen3
    /// from a mere conqueror has no bloodline advantage).
    function budFromBud(uint32 worldId, uint8 slot, uint32 srcWorldId, uint8 srcSlot, uint32 seed)
        external
    {
        World storage w = worlds[worldId];
        if (!w.live) revert BadWorld();
        if (srcSlot >= SLOTS) revert BadSlot();
        Bud storage src = buds[msg.sender][srcWorldId][srcSlot];
        if (!src.exists) revert NoBud();
        if (!src.certified) revert SourceNotCertified();
        if (w.sources != 0 && (srcWorldId >= 64 || (w.sources >> srcWorldId) & 1 == 0)) revert SourceNotAllowed();
        // LINEAGE: the source's lineage plus the source world itself (gated
        // worlds only — retention races their probe pools)
        uint64 lin = src.lineage;
        if (srcWorldId < 64 && worlds[srcWorldId].gate.probeRaces != 0) lin |= uint64(1) << srcWorldId;
        _bud(worldId, slot, budCarId(msg.sender, srcWorldId, srcSlot), seed, lin);
    }

    function _bud(uint32 worldId, uint8 slot, uint256 parentCarId, uint32 seed, uint64 lineage) internal {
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
        // PROMOTION (owner ruling 2026-09-30 #4): a verb world grows the bud's
        // NN heads in place — the budded movement brain's trunk and movement
        // columns are copied byte-exact, the new verb columns start at zero.
        uint8 to = worlds[worldId].promoteTo;
        if (to > kind && kind >= 2) engine.promoteHeads(childId, childId, to, seed);
        Bud storage b = buds[msg.sender][worldId][slot];
        bool rebirth = b.exists;
        b.exists = true;
        b.certified = false;
        b.races = 0;
        b.trials = 0;
        b.walk = seed;
        b.graduated = 0;
        b.probes = 0;
        b.lineage = lineage;
        b.retained = 0;
        b.sinceProbe = 0;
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
        if (w.gate.probeRaces != 0) {
            // THE GATE: a graduated rung is locked; a rung trains only once its
            // prerequisites graduated.
            if ((b.graduated >> rungIdx) & 1 == 1) revert RungGraduated();
            uint64 pre = _prereq(worldId, rungIdx);
            if (b.graduated & pre != pre) revert RungLocked();
            // THE STOP RULE: probe the rung every PROBE_DUE races
            // (and probe it before switching rungs: no rung trains unprobed)
            uint16 since = b.sinceProbe;
            if ((since != 0 && b.lastRung != rungIdx) || since + n > PROBE_DUE) revert ProbeDue();
            b.sinceProbe = since + uint16(n);
            b.lastRung = uint8(rungIdx);
        }
        uint256 trk = w.rungTracks[rungIdx];

        uint256[] memory ids = new uint256[](1);
        ids[0] = budCarId(msg.sender, worldId, slot);
        uint8 kind = engine.brainKind(ids[0]);
        for (uint32 s; s < n; s++) _trainRace(w, b, s, ids, trk, kind);
        b.races += n;
        emit Trained(msg.sender, worldId, slot, trk, n, b.races);
    }

    /// One training race (train()'s loop body, split out for the stack): the
    /// bud's s-th race of this tx, lifetime index b.races + s.
    function _trainRace(World storage w, Bud storage b, uint32 s, uint256[] memory ids, uint256 trk, uint8 kind)
        internal
    {
        uint32 life = b.races + s;
        QRaceEngine.RaceCfg memory cfg = CampaignLib.trainCfg(life, b.walk, kind, w.mode);
        uint64 graduated = b.graduated;
        uint8 every = w.gate.rehearseEvery;
        uint8 pe = w.priorEvery;
        if (graduated != 0 && every != 0 && life % every == every - 1) {
            // REHEARSAL: 1 race in rehearseEvery replays a graduated rung
            // (round-robin in rung order) — the measured anti-forgetting lever.
            trk = w.rungTracks[_kthBit(graduated, (life / every) % _popcount(graduated))];
        } else if (pe != 0 && b.lineage != 0 && life % pe == 0) {
            // LINEAGE REHEARSAL (ruling 2026-10-02 #3): a lesson of a world the
            // bud's lineage certified, round-robin over all of their rungs
            trk = _priorTrack(b.lineage, life / pe);
        }
        if (graduated != 0) {
            uint32 aa = w.gate.alphaAfterPpm;
            if (kind != 0 && aa != 0) cfg.alphaPpm = aa;
        }
        if (kind >= 3) cfg.nnTrainMask = w.trainMask;
        CampaignLib.race(engine, CampaignLib.rulesOf(w.mode), msg.sender, ids, trk, cfg);
    }

    /// The k-th lesson track (mod the total) over every lineage world's rungs,
    /// worlds in id order.
    function _priorTrack(uint64 lin, uint256 k) internal view returns (uint256) {
        uint256 tot;
        for (uint256 i; lin >> i != 0; i++) if ((lin >> i) & 1 == 1) tot += worlds[uint32(i)].rungTracks.length;
        k %= tot;
        for (uint256 i;; i++) {
            if ((lin >> i) & 1 == 1) {
                uint256[] storage r = worlds[uint32(i)].rungTracks;
                if (k < r.length) return r[k];
                k -= r.length;
            }
        }
    }

    // ----------------------------------------------------------------- probe
    /// A rung's PROBE — eval only (weights untouched): probeRaces races on the
    /// rung's pool (consecutive draws from a per-attempt offset), then
    /// reviewRaces over the OTHER graduated rungs' pools (round-robin), every
    /// race scored against ceil(draw optimal * probeMultBps / 1e4). Stops at
    /// the first race over its bar (the result cannot change). Passing an
    /// unlocked, ungraduated rung of an uncertified bud GRADUATES it. Free
    /// beyond gas, like the Trial; probing never trains. `steps[i]` 0 == DNF.
    function probe(uint32 worldId, uint8 slot, uint256 rungIdx)
        external
        returns (bool passed, bool graduated, uint16[] memory steps, uint16[] memory bars)
    {
        if (slot >= SLOTS) revert BadSlot();
        Bud storage b = buds[msg.sender][worldId][slot];
        if (!b.exists) revert NoBud();
        World storage w = worlds[worldId];
        Gate memory g = w.gate;
        if (g.probeRaces == 0) revert NotGated();
        if (rungIdx >= w.rungTracks.length) revert BadWorld();
        uint32 seedBase;
        unchecked {
            seedBase = uint32(uint256(keccak256(abi.encodePacked("WC.probe", msg.sender, worldId, slot, rungIdx, b.probes))));
        }
        b.probes++;
        if (b.lastRung == rungIdx) b.sinceProbe = 0; // the stop rule: the rung was probed
        uint64 others = b.graduated & ~uint64(1 << rungIdx);
        uint256 cnt = _popcount(others);
        uint256 total = g.probeRaces + (cnt == 0 ? 0 : g.reviewRaces);
        steps = new uint16[](total);
        bars = new uint16[](total);
        uint256[] memory ids = new uint256[](1);
        ids[0] = budCarId(msg.sender, worldId, slot);
        uint8 kind = engine.brainKind(ids[0]);
        passed = true;
        uint256 done;
        for (uint256 k; k < total && passed; k++) {
            (steps[k], bars[k], passed) = _probeRace(worldId, rungIdx, g, others, cnt, seedBase, k, ids, kind);
            done = k + 1;
        }
        assembly ("memory-safe") {
            mstore(steps, done)
            mstore(bars, done)
        }
        if (passed && !b.certified && (b.graduated >> rungIdx) & 1 == 0) {
            uint64 pre = _prereq(worldId, rungIdx);
            if (b.graduated & pre == pre) {
                b.graduated |= uint64(1 << rungIdx);
                graduated = true;
            }
        }
        emit Probe(msg.sender, worldId, slot, rungIdx, passed, graduated, steps, bars);
    }

    /// One probe race k: the rung's own pool for k < probeRaces, then the
    /// review races over the other graduated rungs' pools. Returns (steps or 0
    /// on DNF, the draw's bar).
    function _probeRace(
        uint32 worldId,
        uint256 rungIdx,
        Gate memory g,
        uint64 others,
        uint256 cnt,
        uint32 seedBase,
        uint256 k,
        uint256[] memory ids,
        uint8 kind
    ) internal returns (uint16, uint16, bool) {
        uint256 e;
        uint32 seed;
        unchecked {
            if (k < g.probeRaces) {
                uint256[] storage pool = probePool[worldId][rungIdx];
                e = pool[(seedBase + k) % pool.length];
                seed = seedBase + uint32(k * 977);
            } else {
                uint256 r = k - g.probeRaces;
                uint256[] storage pool = probePool[worldId][_kthBit(others, (seedBase + r) % cnt)];
                e = pool[((seedBase >> 8) + r) % pool.length];
                seed = seedBase + uint32(7919 * (r + 1));
            }
        }
        World storage w = worlds[worldId];
        return _evalRace(w, w, e, seed, g.probeEps, g.probeMultBps, ids, kind, false);
    }

    /// One eval race of pool entry `e` (packed trackId << 16 | optimalTicks)
    /// under the content world `c`'s mode and tick budget and the bud's own
    /// world `w`'s rules. Racing: (steps or 0 on DNF, the bar ceil(opt * mult),
    /// within it). EVENT_COUNT: (events, the minimum `mult`, events >= it).
    /// `capped` stops the race at its bar (retain(): same verdict, less gas).
    function _evalRace(
        World storage w,
        World storage c,
        uint256 e,
        uint32 seed,
        uint8 eps,
        uint16 mult,
        uint256[] memory ids,
        uint8 kind,
        bool capped
    ) internal returns (uint16 score, uint16 bar, bool ok) {
        bool ev = c.mode.winCondition == MS_WIN_EVENT_COUNT;
        bar = ev ? mult : CampaignLib.barTicksOf(uint16(e), mult);
        QRaceEngine.RaceCfg memory cfg = CampaignLib.trialCfg(capped && !ev ? bar : c.trialMaxTicks, kind, seed, c.mode);
        cfg.raceEps[0] = eps;
        (, bool fin, uint16 st) = CampaignLib.race(engine, CampaignLib.rulesOf(w.mode), msg.sender, ids, e >> 16, cfg);
        if (ev) {
            score = uint16(eventTally(engine, msg.sender, c.mode.winEventClass));
            ok = score >= bar;
        } else {
            score = fin ? st : 0;
            ok = fin && st <= bar;
        }
    }

    // ---------------------------------------------------------------- retain
    /// RETENTION (owner ruling 2026-10-02 #3): eval-only races on FRESH draws
    /// of a lineage world `prior` — `retainRaces` draws over its probe pools
    /// (rung round-robin from a per-attempt offset), each within that world's
    /// probe bar, stopping at the first miss. A pass is RECORDED only once every
    /// rung of this world graduated (the weights can no longer change), and the
    /// Trial needs every lineage world recorded. Free beyond gas; never trains.
    function retain(uint32 worldId, uint8 slot, uint32 prior)
        external
        returns (bool passed, bool recorded, uint16[] memory steps, uint16[] memory bars)
    {
        if (slot >= SLOTS) revert BadSlot();
        Bud storage b = buds[msg.sender][worldId][slot];
        if (!b.exists) revert NoBud();
        World storage w = worlds[worldId];
        uint256 n = w.retainRaces;
        if (n == 0) revert NotGated();
        if (prior >= 64 || (b.lineage >> prior) & 1 == 0) revert BadWorld();
        uint32 seedBase;
        unchecked {
            seedBase = uint32(uint256(keccak256(abi.encodePacked("WC.retain", msg.sender, worldId, slot, prior, b.probes))));
        }
        b.probes++;
        World storage p = worlds[prior];
        steps = new uint16[](n);
        bars = new uint16[](n);
        uint256[] memory ids = new uint256[](1);
        ids[0] = budCarId(msg.sender, worldId, slot);
        uint8 kind = engine.brainKind(ids[0]);
        passed = true;
        uint256 done;
        for (uint256 k; k < n && passed; k++) {
            uint256 e;
            uint32 seed;
            unchecked {
                uint256[] storage pool = probePool[prior][(seedBase + k) % p.rungTracks.length];
                e = pool[((seedBase >> 8) + k) % pool.length];
                seed = seedBase + uint32(7919 * (k + 1));
            }
            (steps[k], bars[k], passed) = _evalRace(w, p, e, seed, p.gate.probeEps, p.gate.probeMultBps, ids, kind, true);
            done = k + 1;
        }
        assembly ("memory-safe") {
            mstore(steps, done)
            mstore(bars, done)
        }
        if (passed && !b.certified && b.graduated == _all(w)) {
            b.retained |= uint64(1) << prior;
            recorded = true;
        }
        emit Retain(msg.sender, worldId, slot, prior, passed, recorded, steps, bars);
    }

    /// Every rung of `w` (the graduated mask that unlocks its Trial).
    function _all(World storage w) internal view returns (uint64) {
        return uint64((uint256(1) << w.rungTracks.length) - 1);
    }

    /// THE TRIAL LOCK (owner ruling 2026-10-02 #2): a gated world's Trial opens
    /// only once every rung graduated and every lineage world was retained.
    function _trialOpen(World storage w, Bud storage b) internal view returns (bool) {
        return w.gate.probeRaces == 0
            || (b.graduated == _all(w) && (w.retainRaces == 0 || b.lineage & ~b.retained == 0));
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
        if (!_trialOpen(w, b)) revert TrialLocked();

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
        uint256 plen = trialPool[worldId].length;
        uint256 within;
        uint256 run;
        for (uint256 r; r < TRIAL_RACES; r++) {
            // pooled: stop once certification is impossible (gas: a DNF race
            // runs the whole tick budget)
            if (plen != 0 && r - within > TRIAL_RACES - w.trialNeed) break;
            run = r + 1;
            (uint32 score, bool ok) = _trialRace(worldId, ids, kind, seedBase, r);
            total += score;
            if (ok) within++;
        }
        meanX10 = plen == 0 ? total * 10 / uint32(TRIAL_RACES) : total * 10 / uint32(run);
        b.trials++;
        // Pooled: >= trialNeed races within their bar. Legacy: EVENT_COUNT
        // deliveries >= bar; racing finish-time mean <= bar.
        if (plen != 0) certified = within >= w.trialNeed;
        else certified = eventCount ? (meanX10 >= w.trialBarX10) : (meanX10 <= w.trialBarX10);
        if (certified) b.certified = true;
        emit Trial(msg.sender, worldId, slot, meanX10, certified);
    }

    /// One Trial race r: the legacy single track, or (POOLED) the pool's
    /// (seedBase + r)-th draw scored against a multiple of THAT draw's optimal
    /// time. Returns (score, within its bar).
    function _trialRace(uint32 worldId, uint256[] memory ids, uint8 kind, uint32 seedBase, uint256 r)
        internal
        returns (uint32 score, bool ok)
    {
        World storage w = worlds[worldId];
        uint256[] storage pool = trialPool[worldId];
        QRaceEngine.RaceCfg memory cfg;
        cfg.raceEps = new uint8[](1);
        cfg.raceEps[0] = TRIAL_EPS;
        cfg.maxTicks = w.trialMaxTicks;
        cfg.nnExtInputs = kind != 0;
        unchecked {
            cfg.seed = seedBase + uint32(r * 977);
        }
        cfg = ModeCfgLib.applyMode(cfg, w.mode);
        uint256 e = pool.length == 0 ? 0 : pool[(uint256(seedBase) + r) % pool.length];
        (, bool fin, uint16 steps) = CampaignLib.race(
            engine, CampaignLib.rulesOf(w.mode), msg.sender, ids, pool.length == 0 ? w.trialTrack : e >> 16, cfg
        );
        // ok only counts for a POOLED Trial: EVENT_COUNT -> events >= the per-race
        // minimum (trialMultBps); racing -> finished within the draw's bar
        if (w.mode.winCondition == MS_WIN_EVENT_COUNT) {
            score = eventTally(engine, msg.sender, w.mode.winEventClass);
            ok = pool.length != 0 && score >= w.trialMultBps;
        } else {
            score = fin ? steps : w.trialDnf;
            ok = fin && pool.length != 0 && steps <= CampaignLib.barTicksOf(uint16(e), w.trialMultBps);
        }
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

    /// The world's curriculum gate + pooled-Trial + brain spec (all zero ==
    /// a legacy world).
    function gateInfo(uint32 worldId)
        external
        view
        returns (Gate memory gate, uint256 trialDraws, uint16 trialMultBps, uint8 trialNeed, uint8 promoteTo, uint16 trainMask)
    {
        World storage w = worlds[worldId];
        return (w.gate, trialPool[worldId].length, w.trialMultBps, w.trialNeed, w.promoteTo, w.trainMask);
    }

    /// Rung i's probe pool / the pooled Trial (packed trackId << 16 | optimalTicks).
    function probePoolOf(uint32 worldId, uint256 rung) external view returns (uint256[] memory) {
        return probePool[worldId][rung];
    }

    function trialPoolOf(uint32 worldId) external view returns (uint256[] memory) {
        return trialPool[worldId];
    }

    /// A bud's curriculum state: graduated rungs, rungs it may train now, and
    /// its probe count.
    function rungState(address player, uint32 worldId, uint8 slot)
        external
        view
        returns (uint64 graduated, uint64 trainable, uint32 probes)
    {
        Bud storage b = buds[player][worldId][slot];
        graduated = b.graduated;
        probes = b.probes;
        uint256 n = worlds[worldId].rungTracks.length;
        for (uint256 i; i < n; i++) {
            uint64 pre = _prereq(worldId, i);
            if ((graduated >> i) & 1 == 0 && graduated & pre == pre) trainable |= uint64(1 << i);
        }
    }

    /// A bud's cumulative-skill state + the world's settings: its lineage
    /// worlds, which of them it retained, the world's priorEvery / retainRaces /
    /// allowed sources, and whether its Trial is open (the lock), plus the races
    /// trained on its current rung since that rung's last probe (the stop rule).
    function lineageOf(address player, uint32 worldId, uint8 slot)
        external
        view
        returns (uint64 lineage, uint64 retained, uint8 priorEvery, uint8 retainRaces, uint64 sources, bool trialOpen, uint16 sinceProbe)
    {
        Bud storage b = buds[player][worldId][slot];
        World storage w = worlds[worldId];
        return (b.lineage, b.retained, w.priorEvery, w.retainRaces, w.sources, _trialOpen(w, b), b.sinceProbe);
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
