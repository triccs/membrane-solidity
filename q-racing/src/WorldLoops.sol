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
/// DAILY = TWO THINGS (owner ruling 2026-09-29, DEV-NOTES "Daily ghost wager"):
///   - claimDaily: the SOLO daily on the day's shared maze; the objective mints
///     dailyReward once per (wallet, world, day). The old "ghost tier = 2x
///     reward" path is gone.
///   - commitDailyWager / settleDailyWager: the GHOST race as a BYTES wager
///     (burn at commit, future-blockhash seed, permissionless settle with
///     re-arm; win = 2x stake + dailyReward, loss = the stake stays burned),
///     one attempt per (wallet, world, day). Separate from the trial-track
///     challengeWorldGhost wager below, which is unchanged.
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

    // --- DAILY v2: world maze (2026-09-28) ------------------------------------
    /// WorldDailyMaze seed space for campaign worlds (community worlds use 2).
    uint8 public constant MAZE_SPACE = 1;
    WorldDailyMaze public dailyMaze; // SET-ONCE (setDailyMaze)
    mapping(uint32 => DailyMazeSpec) internal _mazeSpec; // worldId => spec (w == 0: legacy rung daily)
    mapping(uint32 => uint256) public dailyGhost;        // worldId => daily ghost carId (0 = the wager ghost)
    mapping(uint32 => bool) public dailyGhostOff;        // worldId => no daily ghost (no daily wager)

    // --- DAILY GHOST WAGER (owner ruling 2026-09-29) --------------------------
    // The solo daily and the ghost race are two SEPARATE things. The ghost race
    // is a BYTES wager on the day's maze vs the world's daily ghost: commit
    // burns the stake and fixes a FUTURE block; settle (permissionless) races
    // with seed keccak(blockhash(target), player, world, day). WIN mints
    // WAGER_WIN_MULT x stake + the world's dailyReward (snapshotted at commit);
    // LOSS pays nothing — the burned stake is a BYTES sink. ONE attempt per
    // wallet per world per day (keyed by the commit day).
    //
    // INFLATION CAPS (owner rulings 2026-09-29): a skilled player (a certified
    // bud may beat the ghost far more than half the time) nets +stake minted
    // per win, so the double is capped twice:
    //   1. PRIMARY — per-wallet stake cap: stake <= dailyReward x stakeMultPct
    //      / 100 (default 100 = the world's normal daily payout; owner-tunable
    //      up to MAX_WAGER_STAKE_MULT_PCT), and never above MAX_STAKE.
    //   2. SAFETY VALVE — a per-world per-day DOUBLE budget: the "+stake" part
    //      of every win (the BYTES minted beyond the returned stake and the
    //      daily reward) is drawn from dailyReward x budgetMult (default
    //      DEFAULT_WAGER_BUDGET_MULT, generous so it rarely binds; code-capped).
    //      First-come at SETTLE time; once spent, a win pays stake back + the
    //      daily reward only (a partial remainder pays partially).
    /// Stake floor: 1 BYTES (0 decimals). FLAGGED owner values: every default.
    uint256 public constant WAGER_MIN_STAKE = 1;
    uint256 public constant WAGER_WIN_MULT = 2;
    uint16 public constant DEFAULT_WAGER_STAKE_MULT_PCT = 100;  // stake <= 1 x dailyReward
    uint16 public constant MAX_WAGER_STAKE_MULT_PCT = 500;      // code cap: <= 5 x dailyReward
    uint16 public constant DEFAULT_WAGER_BUDGET_MULT = 100;     // 100 x dailyReward of doubles / world / day
    uint16 public constant MAX_WAGER_BUDGET_MULT = 1000;        // code cap
    struct WagerTerms {
        uint16 stakeMultPct; // 0 = DEFAULT_WAGER_STAKE_MULT_PCT
        uint16 budgetMult;   // 0 = DEFAULT_WAGER_BUDGET_MULT
    }
    mapping(uint32 => WagerTerms) public wagerTerms;
    /// day => worldId => the double ("+stake") BYTES already minted that day.
    mapping(uint32 => mapping(uint32 => uint256)) public wagerDoubleMinted;
    /// Net BYTES flow of the daily wager (all worlds, all time), for tuning:
    /// burned = every committed stake; minted = every win payout (returned
    /// stake + double + reward). Net inflation = minted - burned.
    uint256 public wagerBurnedTotal;
    uint256 public wagerMintedTotal;
    struct DailyWager {
        bool pending;
        uint32 worldId;
        uint32 day;         // the commit day: the maze, the reward and the attempt slot
        uint64 targetBlock; // blockhash(targetBlock) seeds the race
        uint16 maxTicks;    // the day's tick budget, snapshotted with the track
        uint256 stake;
        uint256 reward;     // dailyReward at commit (owner cannot move it mid-flight)
        uint256 ghostId;    // daily ghost at commit (owner cannot swap the matchup)
        uint256 frozenId;   // the bud's brain, cloned to a frozen carId at commit
        uint256 track;      // the day's maze (or legacy rung) at commit
    }
    /// One pending daily wager per wallet (PocketGP.ghostCommits idiom).
    mapping(address => DailyWager) public dailyWagers;
    // day => worldId => player => the day's one wager attempt is used.
    mapping(uint32 => mapping(uint32 => mapping(address => bool))) public dailyWagered;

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
    error WagerUsed();            // the day's one ghost-wager attempt on this world is spent
    error BadWagerTerms();        // a multiple above its code cap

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
    event DailyWagerCommitted(
        address indexed player, uint32 indexed worldId, uint32 day, uint8 slot, uint256 stake, uint256 ghostCarId, uint64 targetBlock
    );
    event DailyWagerRearmed(address indexed player, uint64 targetBlock);
    event WagerTermsSet(uint32 indexed worldId, uint16 stakeMultPct, uint16 budgetMult);
    /// `payout` = BYTES minted (0 on a loss: the stake stays burned); on a win
    /// it is stake + `doubled` (the budget-capped double) + the daily reward.
    event DailyWagerSettled(
        address indexed player, uint32 indexed worldId, uint32 day, uint256 stake, bool won, uint256 payout, uint256 doubled, uint32 seed
    );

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

    /// The DAILY WAGER's ghost. enabled=false: no ghost (no daily wager). Else
    /// `ghostCarId` (certified stock the owner minted, like the wager ghost; a
    /// GhostPack champion id works too) or 0 = the registered wager ghost.
    /// Unlike the trial-track wager (registerWorldGhost) this is allowed on
    /// mode worlds: the daily wager scores by the world's own objective
    /// (EVENT_COUNT: strictly more events than the ghost; DailyRaceLib.score).
    function registerDailyGhost(uint32 worldId, uint256 ghostCarId, bool enabled) external onlyOwner {
        (,,, bool wLive,,,) = campaign.worldInfo(worldId);
        if (!wLive) revert BadWorld();
        dailyGhost[worldId] = ghostCarId;
        dailyGhostOff[worldId] = !enabled;
        emit DailyGhostRegistered(worldId, ghostCarId, enabled);
    }

    /// The daily wager's inflation caps for `worldId` (0 = the default; each
    /// multiple is code-capped). Takes effect for later commits (stake cap)
    /// and later settles (the day's double budget).
    function setWagerTerms(uint32 worldId, uint16 stakeMultPct, uint16 budgetMult) external onlyOwner {
        if (stakeMultPct > MAX_WAGER_STAKE_MULT_PCT || budgetMult > MAX_WAGER_BUDGET_MULT) revert BadWagerTerms();
        wagerTerms[worldId] = WagerTerms(stakeMultPct, budgetMult);
        emit WagerTermsSet(worldId, stakeMultPct, budgetMult);
    }

    // ---------------------------------------------------------------- daily
    /// The per-world SOLO DAILY (owner ruling 2026-09-29: the solo daily and
    /// the ghost race are two separate things; the ghost race is the daily
    /// WAGER below). PocketGP's shared daily, per world:
    ///   TRACK  today's maze in the world's style (WorldDailyMaze, rolled once
    ///          per world per day from (world, day) — identical for everyone,
    ///          never trained on) when the world has a registered DailyMazeSpec;
    ///          otherwise (or if no valid maze could be rolled today) the legacy
    ///          day-index rotation over the world's rungs.
    ///   RACE   SOLO at eval nerves (DailyRaceLib, the byte-identical pre-v2
    ///          solo cfg + the world's mode).
    ///   PAY    the objective (finish / >= 1 tallied event) mints dailyReward,
    ///          once per day per (player, world).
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
        WorldRegistry.ModeSpec memory m = campaign.worldMode(worldId);
        uint8 rank;
        bool fin;
        {
            uint256[] memory ids = new uint256[](1);
            ids[0] = carId;
            // block-stable, owner-free daily seed: pure (day, world, track).
            uint32 seed = uint32(uint256(keccak256(abi.encodePacked("WL.daily", worldId, d, track))));
            // the world's frozen creator mode applied unconditionally (zero spec
            // == byte-exact no-op); under the world's pinned rules version
            QRaceEngine.RaceCfg memory cfg =
                DailyRaceLib.raceCfg(seed, maxTicks, false, engine.brainKind(carId) != 0, m);
            (rank, fin, steps) = CampaignLib.race(engine, CampaignLib.rulesOf(m), msg.sender, ids, track, cfg);
        }
        // The objective: a finish for a racing world; >=1 event of the world's
        // OWN tallied class for an EVENT_COUNT world (finish tiles are disarmed).
        (achieved,) = DailyRaceLib.score(engine, msg.sender, m, rank, fin, false);
        // Monday yield pot (the Treasury decides Monday + once-per-bud-per-week).
        if (achieved && address(treasury) != address(0)) treasury.recordDailyFinisher(carId, msg.sender);

        bool paid;
        if (achieved && !dailyClaimed[d][worldId][msg.sender]) {
            dailyClaimed[d][worldId][msg.sender] = true;
            paid = true;
            token.mint(msg.sender, dailyReward[worldId]);
        }
        emit DailyRun(msg.sender, worldId, slot, d, track, achieved, steps, paid);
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

    /// The ghost a world's daily WAGER races against (0 = no wager): the
    /// owner's registerDailyGhost pick, else the registered wager ghost.
    function dailyGhostOf(uint32 worldId) public view returns (uint256) {
        if (dailyGhostOff[worldId]) return 0;
        uint256 g = dailyGhost[worldId];
        return g != 0 ? g : worldGhost[worldId];
    }

    function dailyMazeSpecOf(uint32 worldId) external view returns (DailyMazeSpec memory) {
        return _mazeSpec[worldId];
    }

    // ------------------------------------------------------ daily ghost wager
    /// The frozen commit-scoped clone of a daily wager's bud (one pending daily
    /// wager per wallet, so one slot per rules version suffices). Its own
    /// keccak namespace, disjoint from frozenCarIdFor (the trial-track wager's
    /// clone), so both wagers can be pending at once.
    function dailyWagerCarId(address player, uint16 v) public pure returns (uint256) {
        return uint256(keccak256(abi.encodePacked("WL.dwager", player, v)));
    }

    /// The per-wallet stake cap: dailyReward x stakeMultPct / 100, <= MAX_STAKE.
    function wagerMaxStake(uint32 worldId) public view returns (uint256 m) {
        uint16 k = wagerTerms[worldId].stakeMultPct;
        m = dailyReward[worldId] * (k == 0 ? DEFAULT_WAGER_STAKE_MULT_PCT : k) / 100;
        if (m > MAX_STAKE) m = MAX_STAKE;
    }

    /// The per-world per-day DOUBLE budget (in BYTES) for a daily reward `r`.
    function _wagerBudget(uint32 worldId, uint256 r) internal view returns (uint256) {
        uint16 k = wagerTerms[worldId].budgetMult;
        return r * (k == 0 ? DEFAULT_WAGER_BUDGET_MULT : k);
    }

    /// What is left of `worldId`'s double budget on `day` (at the current
    /// dailyReward; a settle uses the reward its commit snapshotted).
    function wagerBudgetLeft(uint32 worldId, uint32 day) external view returns (uint256) {
        uint256 b = _wagerBudget(worldId, dailyReward[worldId]);
        uint256 used = wagerDoubleMinted[day][worldId];
        return used >= b ? 0 : b - used;
    }

    /// COMMIT the day's ghost wager on `worldId`. Burns `stake` (it is at risk
    /// from here: a loss never refunds), uses the day's ONE attempt on this
    /// world, snapshots the day's track + tick budget + ghost + reward, clones
    /// the bud's brain (movement AND duel, an exact copy) into a frozen carId
    /// WorldCampaign never touches, and fixes a FUTURE target block. Does NOT
    /// race: the seed needs blockhash(target), unknowable now, so the day's
    /// deterministic race cannot be pre-simulated to bet only on wins.
    ///
    /// Why a clone and not the bud in place: a CERTIFIED bud cannot train
    /// (WorldCampaign.train reverts BudIsCertified), but ANY bud's brain can
    /// still be overwritten mid-flight by a rebirth into its slot
    /// (WorldCampaign._bud), and uncertified buds train freely. The clone is
    /// the only freeze WorldLoops can enforce (the challengeWorldGhost idiom).
    function commitDailyWager(uint32 worldId, uint8 slot, uint256 stake) external {
        if (!dailyLive[worldId]) revert DailyClosed();
        if (slot >= 9) revert BadSlot();
        if (stake < WAGER_MIN_STAKE || stake > wagerMaxStake(worldId)) revert BadStake();
        if (dailyWagers[msg.sender].pending) revert GhostPending();
        uint256 ghost = dailyGhostOf(worldId);
        if (ghost == 0) revert NoGhost();
        uint32 d = today();
        if (dailyWagered[d][worldId][msg.sender]) revert WagerUsed();
        (bool exists,,,, uint256 budId) = campaign.budInfo(msg.sender, worldId, slot);
        if (!exists) revert NoBud();

        dailyWagered[d][worldId][msg.sender] = true;
        token.burn(msg.sender, stake);
        wagerBurnedTotal += stake;
        (uint256 track, uint16 maxTicks) = _dailyTrack(worldId, d);

        uint16 v = CampaignLib.rulesOf(campaign.worldMode(worldId));
        uint256 frozenId = dailyWagerCarId(msg.sender, v);
        CampaignLib.bindTo(engine, frozenId, v);
        engine.setBrainKind(frozenId, engine.brainKind(budId), d);
        engine.breedBrains(budId, budId, frozenId, d, 0, 100); // exact clone (movement + duel)

        uint64 target = uint64(block.number + GHOST_SETTLE_DELAY);
        dailyWagers[msg.sender] = DailyWager({
            pending: true,
            worldId: worldId,
            day: d,
            targetBlock: target,
            maxTicks: maxTicks,
            stake: stake,
            reward: dailyReward[worldId],
            ghostId: ghost,
            frozenId: frozenId,
            track: track
        });
        emit DailyWagerCommitted(msg.sender, worldId, d, slot, stake, ghost, target);
    }

    /// SETTLE `player`'s daily wager. PERMISSIONLESS (no reveal: the only
    /// hidden input is the future blockhash), so a player who would lose cannot
    /// stall the result away. If the target block has aged out of the 256-block
    /// window (blockhash == 0) the commit is RE-ARMED to a fresh future block —
    /// never voided, never raced on a zero hash (PocketGP.settleGhost).
    /// The race is the DAILY race (DailyRaceLib: head-to-head, contact on, Lane
    /// Blotto, bud eps 4 vs ghost eps 3, noLearnMask 3 freezes both duel brains,
    /// training off freezes both movement brains) on the committed track, and
    /// the win is the daily ghost criterion (DailyRaceLib.score beatGhost).
    function settleDailyWager(address player) external returns (bool settled, bool won) {
        DailyWager storage c = dailyWagers[player];
        if (!c.pending) revert NoGhostCommit();
        if (block.number <= c.targetBlock) revert SeedNotReady();
        bytes32 bh = blockhash(c.targetBlock);
        if (bh == bytes32(0)) {
            c.targetBlock = uint64(block.number + GHOST_SETTLE_DELAY);
            emit DailyWagerRearmed(player, c.targetBlock);
            return (false, false);
        }
        uint32 wid = c.worldId;
        uint32 day = c.day;
        uint32 seed = uint32(uint256(keccak256(abi.encodePacked(bh, player, wid, day))));
        WorldRegistry.ModeSpec memory m = campaign.worldMode(wid);
        {
            uint256[] memory ids = new uint256[](2);
            ids[0] = c.frozenId;
            ids[1] = c.ghostId;
            bool anyNN = engine.brainKind(ids[0]) != 0 || engine.brainKind(ids[1]) != 0;
            QRaceEngine.RaceCfg memory cfg = DailyRaceLib.raceCfg(seed, c.maxTicks, true, anyNN, m);
            (uint8 rank, bool fin,) = CampaignLib.race(engine, CampaignLib.rulesOf(m), msg.sender, ids, c.track, cfg);
            (, won) = DailyRaceLib.score(engine, msg.sender, m, rank, fin, true);
        }
        settled = true;
        uint256 stake = c.stake;
        uint256 payout;
        uint256 doubled;
        if (won) {
            // the double (the "+stake" beyond the returned stake) comes out of
            // the world's day budget, first-come at settle
            uint256 used = wagerDoubleMinted[day][wid];
            uint256 budget = _wagerBudget(wid, c.reward);
            doubled = stake * (WAGER_WIN_MULT - 1);
            if (used + doubled > budget) doubled = used >= budget ? 0 : budget - used;
            wagerDoubleMinted[day][wid] = used + doubled;
            payout = stake + doubled + c.reward;
            wagerMintedTotal += payout;
        }
        delete dailyWagers[player];
        if (payout != 0) token.mint(player, payout);
        emit DailyWagerSettled(player, wid, day, stake, won, payout, doubled, seed);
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
