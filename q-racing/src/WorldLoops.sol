// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {QRaceEngine} from "./QRaceEngine.sol";
import {Bytes} from "./Bytes.sol";
import {WorldRegistry, ModeCfgLib, MS_WIN_FINISH_ORDER, MS_WIN_EVENT_COUNT} from "./WorldRegistry.sol";
import {eventTally} from "./WorldCampaign.sol";
import {CampaignLib} from "./CampaignLib.sol";
import {WorldDailyMaze} from "./WorldDailyMaze.sol";
import {DailyMazeSpec, DailyMazeLib} from "./DailyMazeSpec.sol";
import {DailyRaceLib} from "./DailyRaceLib.sol";

/// The Treasury's Monday-pot entry hook (src/Treasury.sol).
interface ITreasuryRecorder {
    function recordDailyFinisher(uint256 carId, address payee) external returns (bool entered);
}

/// Read surface of WorldCampaign (src/WorldCampaign.sol) that WorldLoops needs:
/// a bud's existence/carId (budInfo — keyed by player, so passing msg.sender
/// both authenticates the caller and locates THEIR bud, exactly the auth idiom
/// the retired GhostChallenge used), a world's rungs + trial track (worldInfo), and the
/// world's frozen creator ModeSpec (worldMode — mode-aware daily + the
/// racing-only wagered-ghost gate).
interface IWorldCampaignView {
    function budInfo(address player, uint32 worldId, uint8 slot)
        external
        view
        returns (bool exists, bool certified, uint32 races, uint32 trials, uint256 carId);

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
        );

    function worldMode(uint32 worldId) external view returns (WorldRegistry.ModeSpec memory);
}

/// @title WorldLoops — the UNIFICATION layer: per-world DAILY + wagerable GHOST.
/// @notice Owner ruling 2026-09-05 ("ONE GAME — UNIFICATION RULING",
///         research/DEV-NOTES.md): each World is a COMPLETE SYSTEM — curriculum
///         rungs (WorldCampaign) + its own DAILY (earnable) + its own wagerable
///         GHOST + its Trial. PocketGP is, in retrospect, the original world;
///         this generalizes its `runDaily` and `challengeGhost`/`settleGhost`
///         loops to EVERY WorldCampaign world. WorldLoops is a caller-registered
///         companion to WorldCampaign — it holds no bud state of its own, it
///         READS buds via WorldCampaign.budInfo and races them on the engine.
///
/// WHAT THIS MIRRORS FROM PocketGP (src/PocketGP.sol), cited:
///   - DAILY: the daily-bucket idiom `mapping(day => mapping(addr => bool))`
///     (PocketGP.dailyClaimed, PocketGP.sol:152) + reward-on-first-finish
///     (PocketGP._runDaily, PocketGP.sol:874-877), extended with a worldId
///     key so the payout is once-per-day PER (player, world).
///   - GHOST WAGER: the decaying win multiplier (_decayMult, PocketGP.sol:138)
///     that defeats retry-until-you-win, MAX_STAKE bound (PocketGP.sol:129),
///     and the once-a-day payout slot (ghostPaidToday, PocketGP.sol:776).
///   - SEED HARDENING (LOAD-BEARING, money race): PocketGP's commit/settle
///     (challengeGhost/settleGhost, PocketGP.sol:693-782) is a two-phase scheme
///     because the engine is deterministic in (seed, both brains) and every
///     brain is public state — a single-tx race could be simulated off-chain and
///     submitted only on winning seeds. Here we combine the SAME future-blockhash
///     unknowability with a player commit-reveal secret (per the requested
///     signature) AND the brain-freeze invariant (PocketGP.sol:785-797) that the
///     seed-hardening design proved is load-bearing (seed hiding alone is
///     insufficient). WorldLoops cannot freeze WorldCampaign.train (a different
///     contract owns the bud's weights), so instead of freezing the bud in place
///     it SNAPSHOTS the bud's brain into a frozen commit-scoped clone at commit
///     time (breedBrains(bud, bud, clone, _, 0, 100) — an exact copy, the
///     GhostPack clone idiom GhostPack.sol:172) and races THAT clone at settle.
///     The clone is a distinct carId WorldCampaign never touches, so once the
///     seed is public the player cannot re-train and re-simulate to grind a win.
///
/// MODE WORLDS (L2 step 4 follow-on, W5 "Delivery" go-live):
///   - DAILY is mode-aware: every daily RaceCfg gets the world's frozen creator
///     ModeSpec via ModeCfgLib.applyMode (the WorldCampaign.train/trial idiom;
///     zero spec == byte-exact no-op for W1-W4), and the payout gate is the
///     world's own objective — finish for racing, >=1 delivery for EVENT_COUNT
///     (finish tiles are disarmed there, so gating on `fin` would never pay).
///   - WAGERED GHOST is racing-only at launch: registerWorldGhost REVERTS
///     (ModeGhostUnsupported) for any non-FINISH_ORDER world, because the
///     settle duel has no measured operating point for mode games — see the
///     guard's comment and campaign-launch-runbook.md's wager-lane ruling.
contract WorldLoops {
    // --- economics (mirrored from PocketGP) --------------------------------
    uint32 public constant DAY = 1 days;
    uint256 public constant MAX_STAKE = 500;                 // PocketGP.sol:129
    uint16 public constant GHOST_MULT_START_PCT = 180;       // PocketGP.sol:130
    uint16 public constant GHOST_MULT_STEP_PCT = 20;         // PocketGP.sol:131
    uint16 public constant GHOST_MULT_FLOOR_PCT = 100;       // PocketGP.sol:132
    uint256 public constant GHOST_SETTLE_DELAY = 4;          // PocketGP.sol:678
    /// After targetBlock + this many blocks an unrevealed commit is stale and
    /// anyone may cancel it (freeing the slot). The stake was already burned at
    /// commit, so a stale commit is simply a forfeited wager — this is only a
    /// slot-cleanup path. (PocketGP's settle is permissionless so it needs no
    /// such path; WorldLoops settle requires the player's reveal, so an
    /// abandoned commit needs an explicit deadline to clear.)
    uint64 public constant COMMIT_TTL = 256;

    // Race nerves. Bud runs at production nerves (mirror WorldCampaign.TRIAL_EPS
    // = 4); the ghost runs at the 3% base PocketGP gives its ghost (PocketGP.sol
    // :745, minus this game's per-day weather which WorldLoops does not model).
    uint8 public constant EVAL_EPS = 4;
    uint8 public constant GHOST_EPS = 3;

    // --- wiring / auth ------------------------------------------------------
    QRaceEngine public immutable engine;
    IWorldCampaignView public immutable campaign;
    Bytes public immutable token;
    address public owner;

    /// SET-ONCE: the q-racing Treasury (owner ruling 2026-09-27). Every
    /// ACHIEVED daily is reported; the Treasury enters the bud into that week's
    /// yield pot iff it is Monday (UTC) and the bud has not entered yet this
    /// week. Unset (0) => dailies run exactly as before.
    ITreasuryRecorder public treasury;
    error TreasuryAlreadySet();

    // --- DAILY per world ----------------------------------------------------
    mapping(uint32 => uint256) public dailyReward;   // worldId => BYTES on finish
    mapping(uint32 => bool) public dailyLive;
    // day => worldId => player => claimed the once-a-day reward (mirror of
    // PocketGP.dailyClaimed, extended with the worldId key).
    mapping(uint32 => mapping(uint32 => mapping(address => bool))) public dailyClaimed;

    // --- DAILY v2: world maze + ghost tier (2026-09-28) ----------------------
    /// The ghost tier pays this multiple of dailyReward IN TOTAL (PocketGP's
    /// "beating the Ghost pays double", PocketGP._runDaily).
    uint256 public constant GHOST_TIER_MULT = 2;
    /// WorldDailyMaze seed space for campaign worlds (community worlds use 2).
    uint8 public constant MAZE_SPACE = 1;
    WorldDailyMaze public dailyMaze; // SET-ONCE (setDailyMaze)
    mapping(uint32 => DailyMazeSpec) internal _mazeSpec; // worldId => spec (w == 0: legacy rung daily)
    mapping(uint32 => uint256) public dailyGhost;        // worldId => daily ghost carId (0 = the wager ghost)
    mapping(uint32 => bool) public dailyGhostOff;        // worldId => solo daily
    // day => worldId => player => ghost tier collected (it includes the base).
    mapping(uint32 => mapping(uint32 => mapping(address => bool))) public dailyGhostClaimed;

    // --- GHOST per world ----------------------------------------------------
    mapping(uint32 => uint256) public worldGhost;    // worldId => ghost brain carId
    mapping(uint32 => bool) public worldGhostLive;
    // day => worldId => player => decay tries / once-a-day payout slot.
    mapping(uint32 => mapping(uint32 => mapping(address => uint16))) public ghostTriesToday;
    mapping(uint32 => mapping(uint32 => mapping(address => bool))) public ghostPaidToday;

    /// One live ghost commit per player wallet (mirror PocketGP.ghostCommits,
    /// PocketGP.sol:679 — keyed by the player across all worlds).
    struct GhostCommit {
        bool pending;
        uint8 slot;
        uint32 worldId;
        uint256 stake;
        uint256 ghostId;    // ghost carId snapshotted at commit (owner cannot swap the matchup mid-flight)
        uint256 frozenId;   // the bud's brain, cloned to a frozen carId at commit
        uint256 trialTrack; // the world's trial track, snapshotted at commit
        uint64 targetBlock; // blockhash(targetBlock) hardens the seed
        uint16 multPct;     // payout rate locked at commit — the burn IS the try
        bytes32 commitHash; // keccak256(reveal): binds the player's seed secret
    }
    mapping(address => GhostCommit) public ghostCommits;

    mapping(address => uint32) public ghostWins;
    mapping(address => uint32) public ghostLosses;

    error NotOwner();
    error BadWorld();
    error BadSlot();
    error NoBud();
    error BadStake();
    error NoGhost();
    error DailyClosed();
    error DailyAlready();      // once-a-day-per-world reward already collected
    error GhostPending();      // settle or cancel the live commit first
    error NoGhostCommit();
    error SeedNotReady();      // the seed block has not been mined yet
    error BadReveal();         // keccak256(reveal) != commitHash
    error NotStale();          // commit not yet past its cancel deadline
    error ModeGhostUnsupported(); // wagered ghosts are racing-only at launch (see registerWorldGhost)
    error BadMazeSpec();          // DailyMazeLib.validate rejected the spec
    error NoDailyMaze();          // rollDaily on a world without a maze spec / roller
    error DailyMazeAlreadySet();

    event DailyRegistered(uint32 indexed worldId, uint256 rewardBytes, bool live);
    event WorldGhostRegistered(uint32 indexed worldId, uint256 ghostCarId, bool live);
    // `achieved` = the daily's objective was met: a finish for a racing world,
    // >=1 delivery for an EVENT_COUNT world (finish tiles are disarmed there).
    event DailyRun(address indexed player, uint32 indexed worldId, uint8 slot, uint32 day, uint256 track, bool achieved, uint16 steps, bool paid);
    event WorldGhostCommitted(address indexed player, uint32 indexed worldId, uint8 slot, uint256 stake, uint16 multPct, uint64 targetBlock);
    event WorldGhostRearmed(address indexed player, uint64 targetBlock);
    event WorldGhostSettled(address indexed player, uint32 indexed worldId, uint256 stake, uint16 multPct, bool won, bool paid);
    event WorldGhostCancelled(address indexed player, uint32 indexed worldId);
    event DailyMazeRegistered(uint32 indexed worldId, uint8 w, uint8 h);
    event DailyGhostRegistered(uint32 indexed worldId, uint256 ghostCarId, bool enabled);
    /// A head-to-head daily's ghost result; `paid` = BYTES minted by this claim.
    event DailyGhostRun(address indexed player, uint32 indexed worldId, uint32 day, uint256 ghostCarId, bool beatGhost, uint256 paid);

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(QRaceEngine _engine, IWorldCampaignView _campaign, Bytes _token) {
        engine = _engine;
        campaign = _campaign;
        token = _token;
        owner = msg.sender;
    }

    function today() public view returns (uint32) {
        return uint32(block.timestamp / 1 days);
    }

    // ---------------------------------------------------------------- admin
    function setTreasury(ITreasuryRecorder t) external onlyOwner {
        if (address(treasury) != address(0)) revert TreasuryAlreadySet();
        treasury = t;
    }

    /// Register (or update) a world's DAILY. rewardBytes is the flat BYTES a
    /// finish pays, once per day per (player, world). live=false closes it.
    function registerDaily(uint32 worldId, uint256 rewardBytes, bool live) external onlyOwner {
        (,,, bool wLive,,,) = campaign.worldInfo(worldId);
        if (!wLive) revert BadWorld();
        dailyReward[worldId] = rewardBytes;
        dailyLive[worldId] = live;
        emit DailyRegistered(worldId, rewardBytes, live);
    }

    /// Register a world's GHOST brain carId — certified stock the owner mints and
    /// trains off this contract (same op as Genesis starter lines / GhostPack
    /// members). WorldLoops only REFERENCES it; the ghost's weights live in the
    /// engine keyed by this carId. live=false closes wagering on that world.
    function registerWorldGhost(uint32 worldId, uint256 ghostCarId, bool live) external onlyOwner {
        (,,, bool wLive,,,) = campaign.worldInfo(worldId);
        if (!wLive) revert BadWorld();
        // RACING-ONLY wagered ghosts at launch (campaign-launch-runbook.md, the
        // L2 step-4 wager-lane ruling): the settle duel (2 cars, D17 Lane Blotto
        // on the trial track) has a measured operating point for FINISH_ORDER
        // worlds only. A mode world's duel (EVENT_COUNT delivery contention,
        // ELIMINATION) has no measurement history, so wagering on one is refused
        // IN CODE rather than by operator discipline — a wrong-scoring ghost
        // must not ship. Lift this guard only together with a measured mode-duel
        // settle design (the engine's rankCars already tallies EVENT_COUNT).
        if (campaign.worldMode(worldId).winCondition != MS_WIN_FINISH_ORDER) revert ModeGhostUnsupported();
        worldGhost[worldId] = ghostCarId;
        worldGhostLive[worldId] = live;
        emit WorldGhostRegistered(worldId, ghostCarId, live);
    }

    // ------------------------------------------------- daily v2 (admin)
    /// SET-ONCE: the shared daily-maze roller (src/WorldDailyMaze.sol). This
    /// contract must be one of its rollers (WorldDailyMaze.setRoller).
    function setDailyMaze(WorldDailyMaze m) external onlyOwner {
        if (address(dailyMaze) != address(0)) revert DailyMazeAlreadySet();
        dailyMaze = m;
    }

    /// Register (or update) a world's DAILY-MAZE spec (w == 0 clears it -> the
    /// legacy rung daily). Validated by DailyMazeLib (the same gate community
    /// worlds use) against the world's frozen ModeSpec; campaign worlds may use
    /// the always-live crate/hurdle rows without declaring them. An update
    /// takes effect from the next UNROLLED day (a rolled day is stored).
    function registerDailyMaze(uint32 worldId, DailyMazeSpec calldata spec) external onlyOwner {
        (,,, bool wLive,,,) = campaign.worldInfo(worldId);
        if (!wLive) revert BadWorld();
        WorldRegistry.ModeSpec memory m = campaign.worldMode(worldId);
        if (!DailyMazeLib.validate(spec, m.winCondition, m.winEventClass, m.carryEnabled, m.tileClasses, false)) {
            revert BadMazeSpec();
        }
        _mazeSpec[worldId] = spec;
        emit DailyMazeRegistered(worldId, spec.w, spec.h);
    }

    /// The daily's ghost. enabled=false: solo daily (base tier only). Else
    /// `ghostCarId` (certified stock the owner minted, like the wager ghost; a
    /// GhostPack champion id works too) or 0 = the registered wager ghost.
    /// Unlike the WAGERED ghost this is allowed on mode worlds: a daily is not a
    /// wager, and its ghost tier scores by the world's own objective
    /// (EVENT_COUNT: strictly more events than the ghost).
    function registerDailyGhost(uint32 worldId, uint256 ghostCarId, bool enabled) external onlyOwner {
        (,,, bool wLive,,,) = campaign.worldInfo(worldId);
        if (!wLive) revert BadWorld();
        dailyGhost[worldId] = ghostCarId;
        dailyGhostOff[worldId] = !enabled;
        emit DailyGhostRegistered(worldId, ghostCarId, enabled);
    }

    // ---------------------------------------------------------------- daily
    /// The per-world DAILY (v2, 2026-09-28 — research/DEV-NOTES.md "World +
    /// community dailies v2"). PocketGP's shared daily, per world:
    ///   TRACK  today's maze in the world's style (WorldDailyMaze, rolled once
    ///          per world per day from (world, day) — identical for everyone,
    ///          never trained on) when the world has a registered DailyMazeSpec;
    ///          otherwise (or if no valid maze could be rolled today) the legacy
    ///          day-index rotation over the world's rungs.
    ///   GHOST  the world's daily ghost (dailyGhostOf: registerDailyGhost, else
    ///          the registered wager ghost), raced HEAD-TO-HEAD — contact on,
    ///          Lane Blotto, bud eps 4 vs ghost eps 3, both duel brains frozen
    ///          (DailyRaceLib). No ghost: the legacy solo race (byte-identical cfg).
    ///   PAY    base tier = the objective (finish / >= 1 event) pays
    ///          dailyReward; ghost tier = beat the ghost (finish ahead / strictly
    ///          more events) pays GHOST_TIER_MULT x dailyReward IN TOTAL (it
    ///          includes the base: claiming it after the base pays the
    ///          difference). Each tier once per day per (player, world).
    /// Attempts beyond gas are free: the seed is a pure function of (world, day,
    /// track), so a retry replays the identical race — only training the bud
    /// changes the outcome (PocketGP's block-stable daily).
    function claimDaily(uint32 worldId, uint8 slot) external returns (bool achieved, uint16 steps) {
        if (!dailyLive[worldId]) revert DailyClosed();
        if (slot >= 9) revert BadSlot();
        (bool exists,,,, uint256 carId) = campaign.budInfo(msg.sender, worldId, slot);
        if (!exists) revert NoBud();

        uint32 d = today();
        (uint256 track, uint16 maxTicks) = _dailyTrack(worldId, d);
        uint256 ghost = dailyGhostOf(worldId);
        WorldRegistry.ModeSpec memory m = campaign.worldMode(worldId);
        uint8 rank;
        bool fin;
        {
            uint256[] memory ids = new uint256[](ghost != 0 ? 2 : 1);
            ids[0] = carId;
            if (ghost != 0) ids[1] = ghost;
            // world-channel senses for NN kinds (either car)
            bool anyNN = engine.brainKind(carId) != 0 || (ghost != 0 && engine.brainKind(ghost) != 0);
            // block-stable, owner-free daily seed: pure (day, world, track).
            uint32 seed = uint32(uint256(keccak256(abi.encodePacked("WL.daily", worldId, d, track))));
            // the world's frozen creator mode applied unconditionally (zero spec
            // == byte-exact no-op); under the world's pinned rules version
            QRaceEngine.RaceCfg memory cfg = DailyRaceLib.raceCfg(seed, maxTicks, ghost != 0, anyNN, m);
            (rank, fin, steps) = CampaignLib.race(engine, CampaignLib.rulesOf(m), msg.sender, ids, track, cfg);
        }
        // The objective: a finish for a racing world; >=1 event of the world's
        // OWN tallied class for an EVENT_COUNT world (finish tiles are disarmed
        // there). The ghost tier: ahead of the ghost / strictly more events.
        bool beat;
        (achieved, beat) = DailyRaceLib.score(engine, msg.sender, m, rank, fin, ghost != 0);
        // Monday yield pot (the Treasury decides Monday + once-per-bud-per-week).
        if (achieved && address(treasury) != address(0)) treasury.recordDailyFinisher(carId, msg.sender);

        uint256 pay = _payDaily(worldId, d, achieved, beat);
        emit DailyRun(msg.sender, worldId, slot, d, track, achieved, steps, pay != 0);
        if (ghost != 0) emit DailyGhostRun(msg.sender, worldId, d, ghost, beat, pay);
    }

    /// Tiered, once-per-day-per-tier payout (see claimDaily).
    function _payDaily(uint32 worldId, uint32 d, bool achieved, bool beat) internal returns (uint256 pay) {
        uint256 r = dailyReward[worldId];
        bool baseDone = dailyClaimed[d][worldId][msg.sender];
        if (beat && !dailyGhostClaimed[d][worldId][msg.sender]) {
            dailyGhostClaimed[d][worldId][msg.sender] = true;
            dailyClaimed[d][worldId][msg.sender] = true;
            pay = r * GHOST_TIER_MULT - (baseDone ? r : 0);
        } else if (achieved && !baseDone) {
            dailyClaimed[d][worldId][msg.sender] = true;
            pay = r;
        }
        if (pay != 0) token.mint(msg.sender, pay);
    }

    /// Today's daily track + tick budget: the world's rolled maze, else the
    /// legacy rung rotation (engine-default ticks).
    function _dailyTrack(uint32 worldId, uint32 d) internal returns (uint256 track, uint16 maxTicks) {
        DailyMazeSpec memory s = _mazeSpec[worldId];
        if (s.w != 0 && address(dailyMaze) != address(0)) {
            (bool ok, uint256 t) = dailyMaze.roll(MAZE_SPACE, worldId, s);
            if (ok) return (t, s.maxTicks);
        }
        (uint256[] memory rungs,,,,,, ) = campaign.worldInfo(worldId);
        if (rungs.length == 0) revert BadWorld();
        track = rungs[uint256(d) % rungs.length];
    }

    /// PERMISSIONLESS: roll today's maze for `worldId` (the first caller of the
    /// day pays the generation gas; claimDaily rolls it too if nobody has).
    function rollDaily(uint32 worldId) external returns (bool ok, uint256 trackId) {
        DailyMazeSpec memory s = _mazeSpec[worldId];
        if (s.w == 0 || address(dailyMaze) == address(0)) revert NoDailyMaze();
        return dailyMaze.roll(MAZE_SPACE, worldId, s);
    }

    /// The ghost a world's daily races against (0 = solo): the owner's
    /// registerDailyGhost pick, else the registered wager ghost.
    function dailyGhostOf(uint32 worldId) public view returns (uint256) {
        if (dailyGhostOff[worldId]) return 0;
        uint256 g = dailyGhost[worldId];
        return g != 0 ? g : worldGhost[worldId];
    }

    function dailyMazeSpecOf(uint32 worldId) external view returns (DailyMazeSpec memory) {
        return _mazeSpec[worldId];
    }

    // ------------------------------------------------------------ ghost wager
    /// What a win would pay right now, per unit staked (percent). Decays with
    /// each attempt today so retry-until-you-win is not a money printer
    /// (mirror PocketGP.ghostMultPct, PocketGP.sol:146).
    function ghostMultPct(uint32 worldId, address who) public view returns (uint16) {
        return _decayMult(ghostTriesToday[today()][worldId][who]);
    }

    function _decayMult(uint256 tries) internal pure returns (uint16) {
        uint256 dec = tries * GHOST_MULT_STEP_PCT;
        return dec + GHOST_MULT_FLOOR_PCT >= GHOST_MULT_START_PCT
            ? GHOST_MULT_FLOOR_PCT
            : uint16(GHOST_MULT_START_PCT - dec);
    }

    /// The frozen commit-scoped clone carId for a player. One commit at a time,
    /// so one clone slot suffices; each commit re-clones over it. keccak-derived,
    /// disjoint by construction (2^-224) from PetNFT ids, the GHOST_BASE family,
    /// WorldCampaign "WC.bud" (and the retired GhostChallenge "GC.bud") namespaces.
    function frozenCarId(address player) public pure returns (uint256) {
        return uint256(keccak256(abi.encodePacked("WL.frozen", player)));
    }

    /// The frozen clone slot for a world pinned to rules version `v`: v1 keeps
    /// the legacy id; another version gets its own id ("WL.frozen", player, v),
    /// bound once to `v` (a rules binding is per car and permanent, so a v1
    /// clone slot can never be reused for a v2 world or vice versa).
    function frozenCarIdFor(address player, uint16 v) public pure returns (uint256) {
        if (v <= 1) return frozenCarId(player);
        return uint256(keccak256(abi.encodePacked("WL.frozen", player, v)));
    }

    /// COMMIT phase. Burns the wager (at risk on every attempt), snapshots the
    /// bud's brain into a frozen clone, locks the payout rate, and fixes a FUTURE
    /// block whose hash hardens the seed. Does NOT race. One live commit per
    /// wallet. `commitHash` = keccak256(reveal): a player-chosen secret so the
    /// settle seed is bound at commit AND unknowable until the target block is
    /// mined (neither the player nor anyone else can pre-select a winning seed).
    function challengeWorldGhost(uint32 worldId, uint8 slot, uint256 wagerBytes, bytes32 commitHash) external {
        if (slot >= 9) revert BadSlot();
        if (!worldGhostLive[worldId]) revert NoGhost();
        if (wagerBytes == 0 || wagerBytes > MAX_STAKE) revert BadStake();
        if (ghostCommits[msg.sender].pending) revert GhostPending();

        (bool exists,,,, uint256 budId) = campaign.budInfo(msg.sender, worldId, slot);
        if (!exists) revert NoBud();
        (, uint256 trialTrack,,,,, ) = campaign.worldInfo(worldId);

        uint32 d = today();
        uint16 multPct = _decayMult(ghostTriesToday[d][worldId][msg.sender]);
        ghostTriesToday[d][worldId][msg.sender]++;
        token.burn(msg.sender, wagerBytes);

        // Snapshot the bud's brain into a frozen clone (exact copy: mutatePct=0,
        // inheritPct=100 — the GhostPack clone idiom). What races at settle is
        // fixed HERE, before the seed is knowable; the clone is a carId
        // WorldCampaign never trains, so the brain cannot be re-rolled once the
        // seed is public. This is WorldLoops' port of PocketGP's brainCommitted
        // freeze (PocketGP.sol:785-797).
        uint16 v = CampaignLib.rulesOf(campaign.worldMode(worldId));
        uint256 frozenId = frozenCarIdFor(msg.sender, v);
        CampaignLib.bindTo(engine, frozenId, v);
        uint8 kind = engine.brainKind(budId);
        uint32 cloneSeed = uint32(uint256(commitHash));
        engine.setBrainKind(frozenId, kind, cloneSeed);
        engine.breedBrains(budId, budId, frozenId, cloneSeed, 0, 100);

        ghostCommits[msg.sender] = GhostCommit({
            pending: true,
            slot: slot,
            worldId: worldId,
            stake: wagerBytes,
            ghostId: worldGhost[worldId],
            frozenId: frozenId,
            trialTrack: trialTrack,
            targetBlock: uint64(block.number + GHOST_SETTLE_DELAY),
            multPct: multPct,
            commitHash: commitHash
        });
        emit WorldGhostCommitted(msg.sender, worldId, slot, wagerBytes, multPct, uint64(block.number + GHOST_SETTLE_DELAY));
    }

    /// SETTLE phase. The player reveals the secret that hashes to their commit;
    /// the frozen clone races the world ghost head-to-head (2 cars) on the
    /// world's trial track. The seed folds the reveal with blockhash(targetBlock)
    /// — deterministic only AFTER the target block is mined, when the brain is
    /// already frozen and the wager already burned, so revealing can never turn a
    /// loss into a win (a rational player always reveals a win and is indifferent
    /// to a loss). If the seed block has aged out of the 256-block window
    /// (blockhash == 0), re-arm to a fresh future block instead of racing on a
    /// constant seed (mirror PocketGP.settleGhost, PocketGP.sol:730-734).
    /// Win pays stake * multPct / 100, once per day per (player, world).
    function settleWorldGhost(bytes32 reveal) external returns (bool settled, bool won) {
        GhostCommit storage c = ghostCommits[msg.sender];
        if (!c.pending) revert NoGhostCommit();
        if (keccak256(abi.encodePacked(reveal)) != c.commitHash) revert BadReveal();
        if (block.number <= c.targetBlock) revert SeedNotReady();

        bytes32 bh = blockhash(c.targetBlock);
        if (bh == bytes32(0)) {
            c.targetBlock = uint64(block.number + GHOST_SETTLE_DELAY);
            emit WorldGhostRearmed(msg.sender, c.targetBlock);
            return (false, false);
        }

        uint256[] memory ids = new uint256[](2);
        ids[0] = c.frozenId;   // the bud's frozen brain snapshot
        ids[1] = c.ghostId;    // the world ghost
        uint8[] memory eps = new uint8[](2);
        eps[0] = EVAL_EPS;
        eps[1] = GHOST_EPS;

        QRaceEngine.RaceCfg memory cfg;
        cfg.training = false;
        cfg.raceEps = eps;
        // keccak, not a same-block mix: every input was fixed at commit except
        // bh; the reveal binds the player's secret, msg.sender decorrelates two
        // settles sharing a target block.
        cfg.seed = uint32(uint256(keccak256(abi.encodePacked(reveal, bh, msg.sender))));
        cfg.nnExtInputs = engine.brainKind(c.frozenId) != 0;
        cfg.duelGame = 1;      // D17 Lane Blotto (mirror PocketGP settle, PocketGP.sol:755)
        cfg.noLearnMask = 3;   // freeze BOTH duel brains: the frozen clone stays frozen and the owner's ghost product is never mutated by a venue run
        // Apply the world's frozen creator mode (WorldCampaign.train/trial
        // idiom; zero spec == byte-exact no-op). registerWorldGhost only admits
        // FINISH_ORDER worlds, so this can arm at most flavor mechanics, never
        // a different win condition — the mode is immutable post-registration,
        // so reading it at settle equals reading it at commit.
        WorldRegistry.ModeSpec memory m = campaign.worldMode(c.worldId);
        cfg = ModeCfgLib.applyMode(cfg, m);
        (uint8 rank,,) = CampaignLib.race(engine, CampaignLib.rulesOf(m), msg.sender, ids, c.trialTrack, cfg);
        settled = true;
        won = rank == 0;

        uint32 wid = c.worldId;
        uint256 stake = c.stake;
        uint16 multPct = c.multPct;
        uint32 d = today();
        delete ghostCommits[msg.sender];

        bool paid;
        if (won) {
            ghostWins[msg.sender]++;
            if (!ghostPaidToday[d][wid][msg.sender]) {
                ghostPaidToday[d][wid][msg.sender] = true;
                paid = true;
                token.mint(msg.sender, stake * multPct / 100);
            }
        } else {
            ghostLosses[msg.sender]++;
        }
        emit WorldGhostSettled(msg.sender, wid, stake, multPct, won, paid);
    }

    /// Clear a stale, unrevealed commit to free the wallet's one commit slot.
    /// Permissionless once past targetBlock + COMMIT_TTL. The stake stays burned
    /// (a forfeited wager, economically a loss) — this pays nothing. This is the
    /// "deadline on unsettled commits" guard: because settle needs the player's
    /// reveal, an abandoned commit could otherwise pin the slot forever.
    function cancelStaleCommit(address player) external {
        GhostCommit storage c = ghostCommits[player];
        if (!c.pending) revert NoGhostCommit();
        if (block.number <= uint256(c.targetBlock) + COMMIT_TTL) revert NotStale();
        uint32 wid = c.worldId;
        ghostLosses[player]++;
        delete ghostCommits[player];
        emit WorldGhostCancelled(player, wid);
    }

    // ---------------------------------------------------------------- views
    function ghostCommitOf(address player)
        external
        view
        returns (bool pending, uint32 worldId, uint8 slot, uint256 stake, uint16 multPct, uint64 targetBlock)
    {
        GhostCommit storage c = ghostCommits[player];
        return (c.pending, c.worldId, c.slot, c.stake, c.multPct, c.targetBlock);
    }
}
