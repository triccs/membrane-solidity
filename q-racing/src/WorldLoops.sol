// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {QRaceEngine} from "./QRaceEngine.sol";
import {Bytes} from "./Bytes.sol";
import {WorldRegistry, ModeCfgLib, MS_WIN_FINISH_ORDER, MS_WIN_EVENT_COUNT} from "./WorldRegistry.sol";
import {eventTally} from "./WorldCampaign.sol";
import {CampaignLib} from "./CampaignLib.sol";
import {CurriculumLib} from "./CurriculumLib.sol";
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
///   - SEED HARDENING (LOAD-BEARING, money race): PocketGP's commit/settle
///     (challengeGhost/settleGhost, PocketGP.sol:693-782) is a two-phase scheme
///     because the engine is deterministic in (seed, both brains) and every
///     brain is public state — a single-tx race could be simulated off-chain and
///     submitted only on winning seeds. Here the seed is a FUTURE blockhash
///     (unknowable at commit) AND the brain-freeze invariant (PocketGP.sol
///     :785-797) that the seed-hardening design proved is load-bearing (seed
///     hiding alone is insufficient). WorldLoops cannot freeze
///     WorldCampaign.train (a different contract owns the bud's weights), so
///     instead of freezing the bud in place it SNAPSHOTS the bud's brain into a
///     frozen commit-scoped clone at commit time (breedBrains(bud, bud, clone,
///     _, 0, 100) — an exact copy, the GhostPack clone idiom GhostPack.sol:172)
///     and races THAT clone at settle. The clone is a distinct carId
///     WorldCampaign never touches, so once the seed is public the player
///     cannot re-train and re-simulate to grind a win.
///
/// DAILY = TWO THINGS (owner ruling 2026-09-29, DEV-NOTES "Daily ghost wager"):
///   - claimDaily: the SOLO daily on the day's shared maze; the objective mints
///     dailyReward once per (wallet, world, day).
///   - the GHOST race is a BYTES WAGER: the DAILY ghost wager (commitDailyWager
///     / settleDailyWager, a track DRAWN AT SETTLE from the world's daily
///     family vs dailyGhostOf; owner rulings 2026-10-03 + 2026-10-04,
///     research/wager-house-edge.md). It is the ONLY ghost wager: the
///     TRIAL-TRACK wager (challengeWorldGhost / settleWorldGhost /
///     registerWorldGhost) was retired 2026-10-04 (its fixed track let a
///     bettor know its bud's static win rate; §4 flag 3). See "GHOST WAGER".
///
/// MODE WORLDS (L2 step 4 follow-on, W5 "Delivery" go-live):
///   - DAILY is mode-aware: every daily RaceCfg gets the world's frozen creator
///     ModeSpec via ModeCfgLib.applyMode (the WorldCampaign.train/trial idiom;
///     zero spec == byte-exact no-op for W1-W4), and the payout gate is the
///     world's own objective — finish for racing, >=1 delivery for EVENT_COUNT
///     (finish tiles are disarmed there, so gating on `fin` would never pay).
///   - The DAILY wager runs on mode worlds too (DailyRaceLib scores by the
///     world's objective).
contract WorldLoops {
    uint32 public constant DAY = 1 days;
    /// The seed block: commit block + 1 (owner ruling 2026-10-04: racing should
    /// feel quick on mainnet; was + 4, the PocketGP delay). WHY + 1 IS AS SAFE
    /// AS + 4 (research/wager-house-edge.md §7.1): the only party that can bias
    /// blockhash(target) is whoever BUILDS the target block (it can grind the
    /// hash through block contents), and every delay d >= 1 hands that power
    /// to exactly one block's builder — the delay changes WHICH block, not how
    /// much bias. d >= 1 is what hides the seed at commit (blockhash(N+1) is
    /// unknowable while block N executes). Earliest settle: block N + 2 (~24 s
    /// at 12 s blocks).
    uint256 public constant GHOST_SETTLE_DELAY = 1;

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

    // --- SOLO DAILY TARGET (2026-10-04, research/dailies-difficulty.md §7) -----
    /// worldId => the SOLO daily's skill target (0 = off: the legacy objective,
    /// a finish / >= 1 event). WHY: an untrained W1 branch-in finished the W2
    /// speed daily 62% and delivered on the W5 daily 38% (measured, §7) — the
    /// daily paid for showing up. Two readings, by the world's ModeSpec:
    ///   RACING (FINISH_ORDER): a TIME TARGET in bps — CommunityLoops' creator
    ///     option (targetMultBps) for campaign worlds: the bud must finish
    ///     within ceil(optimal x target / 10_000) ticks, optimal = the day's
    ///     track's time-optimal finish (CurriculumLib.optimalTicks, the Trial's
    ///     bar function); 10_000..50_000.
    ///   EVENT_COUNT: the per-race event MINIMUM (WorldCampaign's EVENT_COUNT
    ///     probe convention); 1..16.
    /// The ghost wager is unaffected (its bar is the ghost).
    mapping(uint32 => uint16) public dailyTarget;
    /// day => worldId => the day's track's optimal ticks + 1 (computed once a day)
    mapping(uint32 => mapping(uint32 => uint16)) internal _optPlus1;

    // --- GHOST WAGER (owner rulings 2026-09-29, 2026-10-03, 2026-10-04) -------
    // The solo daily and the ghost race are two SEPARATE things; the ghost race
    // is a BYTES wager, the DAILY ghost wager (commitDailyWager /
    // settleDailyWager) — the only ghost wager (the trial-track wager is
    // retired):
    //   - stake 1..dailyReward (the max stake IS the world's daily reward),
    //     BURNED at commit (a loss never refunds);
    //   - fixed at commit: the bud's brain (cloned to a frozen carId), the
    //     ghost, the world's daily family (and tick budget). HIDDEN until
    //     settle: the race seed AND THE TRACK. Both come from
    //     k = keccak(blockhash(commit block + GHOST_SETTLE_DELAY), player,
    //     world, day): the seed is uint32(k), the track a FRESH DRAW of the
    //     world's daily family generator (WorldDailyMaze.draw, keyed by k).
    //     WHY THE TRACK (owner ruling 2026-10-04, research/wager-house-edge.md
    //     §7): with the day's maze public at commit a bettor could simulate
    //     the matchup off-chain and bet only when p > 50% (§1.3 arm P4 beat
    //     the house on several worlds); with the track unknown, all a bettor
    //     knows is its bud's average over the family. Settle is PERMISSIONLESS;
    //   - WIN mints stake + dailyReward x stake / maxStake = WAGER_WIN_MULT x
    //     stake (maxStake == dailyReward: a max-stake win pays 2x the daily
    //     reward in total); LOSS mints nothing. Pure double-or-nothing: net
    //     BYTES per wager = stake x (1 - 2p), a sink iff the bettors' win rate
    //     p < 50% (research/wager-house-edge.md measures p per world);
    //   - ONE attempt per wallet per world per day (the commit day), one
    //     pending commit per wallet; no retries, no decay, no
    //     per-world budget (the 2026-09-29 double budget was removed: uncapped);
    //   - an AGED-OUT target (settled > 256 blocks after it: blockhash == 0) is
    //     FORFEITED, settled as a loss. NOT re-armed: once the target block is
    //     mined the outcome is public, so a re-arm let a player skip a losing
    //     seed by waiting it out and draw a fresh one (a free reroll; PoC in
    //     research/wager-house-edge.md). Winners settle promptly; anyone may.
    uint256 public constant WAGER_MIN_STAKE = 1;
    uint256 public constant WAGER_WIN_MULT = 2;
    /// Net BYTES flow of the ghost wager (all worlds, all time), for tuning:
    /// burned = every committed stake; minted = every win payout (2 x stake).
    /// Net inflation = minted - burned.
    uint256 public wagerBurnedTotal;
    uint256 public wagerMintedTotal;
    struct Wager {
        bool pending;
        uint32 worldId;
        uint32 day;         // the commit day: the attempt slot
        uint64 targetBlock; // blockhash(targetBlock) seeds the race AND the track draw
        uint16 maxTicks;    // the tick budget, snapshotted with the family
        uint8 family;       // the world's daily family at commit (0 = not a family spec)
        uint256 stake;
        uint256 ghostId;    // the ghost at commit (owner cannot swap the matchup)
        uint256 frozenId;   // the bud's brain, cloned to a frozen carId at commit
    }
    /// One pending DAILY wager per wallet (PocketGP.ghostCommits idiom).
    mapping(address => Wager) public dailyWagers;
    // day => worldId => player => the day's one DAILY wager attempt is used.
    mapping(uint32 => mapping(uint32 => mapping(address => bool))) public dailyWagered;

    error NotOwner();
    error BadWorld();
    error BadSlot();
    error NoBud();
    error BadStake();
    error NoGhost();
    error DailyClosed();
    error GhostPending();      // settle the live commit first
    error NoGhostCommit();
    error SeedNotReady();      // the seed block has not been mined yet
    error BadMazeSpec();          // DailyMazeLib.validate rejected the spec
    error NoDailyMaze();          // rollDaily on a world without a maze spec / roller
    error DailyMazeAlreadySet();
    error WagerUsed();            // the day's one attempt at this wager on this world is spent
    error BadTarget();            // setDailyTarget out of bounds for the world's mode

    event DailyRegistered(uint32 indexed worldId, uint256 rewardBytes, bool live);
    // `achieved` = the daily's objective was met: a finish for a racing world,
    // >=1 delivery for an EVENT_COUNT world (finish tiles are disarmed there).
    event DailyRun(address indexed player, uint32 indexed worldId, uint8 slot, uint32 day, uint256 track, bool achieved, uint16 steps, bool paid);
    event DailyMazeRegistered(uint32 indexed worldId, uint8 w, uint8 h);
    event DailyGhostRegistered(uint32 indexed worldId, uint256 ghostCarId, bool enabled);
    event DailyTargetSet(uint32 indexed worldId, uint16 target);
    /// A timed solo daily's result: finish ticks (0 = DNF) vs the day's target.
    event DailyTimed(address indexed player, uint32 indexed worldId, uint32 day, uint16 ticks, uint16 targetTicks);
    event DailyWagerCommitted(
        address indexed player, uint32 indexed worldId, uint32 day, uint8 slot, uint256 stake, uint256 ghostCarId, uint64 targetBlock
    );
    /// `payout` = BYTES minted: 2 x stake on a win, 0 on a loss (the stake
    /// stays burned). `expired` = settled after the seed block aged out of the
    /// 256-block window: forfeited, not raced (`seed` 0, `track` 0). `track` =
    /// the track drawn at settle (its TrackManager id).
    event DailyWagerSettled(
        address indexed player,
        uint32 indexed worldId,
        uint32 day,
        uint256 stake,
        bool won,
        uint256 payout,
        uint32 seed,
        bool expired,
        uint256 track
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

    /// The DAILY WAGER's ghost. enabled=false (or ghostCarId 0): no ghost, no
    /// daily wager. `ghostCarId` = certified stock the owner minted and trained
    /// off this contract (script/RegisterGhosts.s.sol; a GhostPack champion id
    /// works too). Allowed on mode worlds: the daily wager scores by the
    /// world's own objective (EVENT_COUNT: strictly more events than the ghost;
    /// DailyRaceLib.score).
    function registerDailyGhost(uint32 worldId, uint256 ghostCarId, bool enabled) external onlyOwner {
        (,,, bool wLive,,,) = campaign.worldInfo(worldId);
        if (!wLive) revert BadWorld();
        dailyGhost[worldId] = ghostCarId;
        dailyGhostOff[worldId] = !enabled;
        emit DailyGhostRegistered(worldId, ghostCarId, enabled);
    }

    /// The SOLO daily's skill target (see dailyTarget): 0 = off; a racing world
    /// takes a time multiple 10_000..50_000 bps (CommunityLoops' bounds), an
    /// EVENT_COUNT world an event minimum 1..16; ELIMINATION worlds none.
    /// Takes effect on the next claim (the day's optimal time is cached, the
    /// target is not).
    function setDailyTarget(uint32 worldId, uint16 target) external onlyOwner {
        (,,, bool wLive,,,) = campaign.worldInfo(worldId);
        if (!wLive) revert BadWorld();
        if (target != 0) {
            uint8 wc = campaign.worldMode(worldId).winCondition;
            bool ok = wc == MS_WIN_FINISH_ORDER
                ? target >= 10_000 && target <= 50_000
                : wc == MS_WIN_EVENT_COUNT && target <= 16;
            if (!ok) revert BadTarget();
        }
        dailyTarget[worldId] = target;
        emit DailyTargetSet(worldId, target);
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
        {
            uint256[] memory ids = new uint256[](1);
            ids[0] = carId;
            // block-stable, owner-free daily seed: pure (day, world, track).
            uint32 seed = uint32(uint256(keccak256(abi.encodePacked("WL.daily", worldId, d, track))));
            // The objective: a finish for a racing world; >=1 event of the
            // world's OWN tallied class for an EVENT_COUNT world (finish tiles
            // are disarmed).
            (achieved,, steps) = _dailyRace(ids, track, seed, maxTicks, m);
        }
        // SKILL TARGET (worlds that set one): racing — the finish must be
        // within the day's target ticks; EVENT_COUNT — >= the event minimum
        uint16 tg = dailyTarget[worldId];
        if (tg != 0) {
            achieved = m.winCondition == MS_WIN_EVENT_COUNT
                ? DailyRaceLib.tallyOf(engine, msg.sender, m.winEventClass, 0) >= tg
                : _timed(worldId, d, track, tg, achieved, steps);
        }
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

    /// The timed objective: a finish within ceil(optimal x mult / 10_000)
    /// ticks of the day's track. An unfinishable start (optimal == max) makes
    /// any finish meet it.
    function _timed(uint32 worldId, uint32 d, uint256 track, uint16 mult, bool fin, uint16 steps)
        internal
        returns (bool)
    {
        uint16 tgt = dailyTargetOf(worldId, d, mult);
        if (tgt == 0) {
            (uint8 w, uint8 h,, bytes memory tiles,, bytes memory starts) = engine.trackManager().getTrack(track);
            uint16 opt = CurriculumLib.optimalTicks(w, h, tiles, starts);
            if (opt == type(uint16).max) opt = type(uint16).max - 1;
            _optPlus1[d][worldId] = opt + 1;
            tgt = dailyTargetOf(worldId, d, mult);
        }
        emit DailyTimed(msg.sender, worldId, d, fin ? steps : 0, tgt);
        return fin && steps <= tgt;
    }

    /// The day's target ticks for a multiple (0 = the day's optimal time is
    /// not computed yet: the first timed claim of the day computes it).
    function dailyTargetOf(uint32 worldId, uint32 day, uint16 multBps) public view returns (uint16) {
        uint256 o = _optPlus1[day][worldId];
        if (o == 0) return 0;
        uint256 b = ((o - 1) * multBps + 9_999) / 10_000;
        return b > type(uint16).max - 1 ? type(uint16).max - 1 : uint16(b);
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
    /// owner's registerDailyGhost pick.
    function dailyGhostOf(uint32 worldId) public view returns (uint256) {
        return dailyGhostOff[worldId] ? 0 : dailyGhost[worldId];
    }

    function dailyMazeSpecOf(uint32 worldId) external view returns (DailyMazeSpec memory) {
        return _mazeSpec[worldId];
    }

    // ------------------------------------------------------------- ghost wager
    /// The frozen commit-scoped clone of a DAILY wager's bud (one pending daily
    /// wager per wallet, so one slot per rules version suffices; a rules
    /// binding is per car and permanent). keccak-derived, disjoint by
    /// construction (2^-224) from PetNFT ids, the GHOST_BASE family,
    /// WorldCampaign "WC.bud" and the retired GhostChallenge "GC.bud" /
    /// trial-track wager "WL.frozen" namespaces.
    function dailyWagerCarId(address player, uint16 v) public pure returns (uint256) {
        return uint256(keccak256(abi.encodePacked("WL.dwager", player, v)));
    }

    /// The wager's max stake on `worldId`: the world's daily reward (owner
    /// ruling 2026-10-03). 0 (no reward) = no wager.
    function wagerMaxStake(uint32 worldId) public view returns (uint256) {
        return dailyReward[worldId];
    }

    /// COMMIT the day's DAILY ghost wager on `worldId`: a track drawn AT SETTLE
    /// from the world's daily family vs the world's daily ghost. Burns `stake`
    /// (at risk from here: a loss never refunds), uses the day's ONE wager
    /// attempt on this world, clones the bud's brain into a frozen carId and
    /// snapshots the ghost and the world's daily family + tick budget. Does
    /// NOT race and does NOT draw the track: both need blockhash(target),
    /// unknowable now, so neither the seed nor the race's track can be
    /// pre-simulated to bet only on favourable matchups.
    ///
    /// Why a clone and not the bud in place: a CERTIFIED bud cannot train
    /// (WorldCampaign.train reverts BudIsCertified), but ANY bud's brain can
    /// still be overwritten mid-flight by a rebirth into its slot
    /// (WorldCampaign._bud), and uncertified buds train freely. The clone is
    /// the only freeze WorldLoops can enforce.
    function commitDailyWager(uint32 worldId, uint8 slot, uint256 stake) external {
        if (!dailyLive[worldId]) revert DailyClosed();
        uint256 ghost = dailyGhostOf(worldId);
        if (ghost == 0) revert NoGhost();
        uint32 d = today();
        Wager storage c = dailyWagers[msg.sender];
        if (c.pending) revert GhostPending();
        if (dailyWagered[d][worldId][msg.sender]) revert WagerUsed();
        if (slot >= 9) revert BadSlot();
        if (stake < WAGER_MIN_STAKE || stake > dailyReward[worldId]) revert BadStake();
        (bool exists,,,, uint256 budId) = campaign.budInfo(msg.sender, worldId, slot);
        if (!exists) revert NoBud();
        token.burn(msg.sender, stake);
        wagerBurnedTotal += stake;
        dailyWagered[d][worldId][msg.sender] = true;
        uint16 v = CampaignLib.rulesOf(campaign.worldMode(worldId));
        // clone the bud's brain (movement AND duel, an exact copy) into the
        // frozen carId WorldCampaign never touches
        uint256 frozenId = dailyWagerCarId(msg.sender, v);
        CampaignLib.bindTo(engine, frozenId, v);
        engine.setBrainKind(frozenId, engine.brainKind(budId), d);
        engine.breedBrains(budId, budId, frozenId, d, 0, 100);
        DailyMazeSpec memory s = _mazeSpec[worldId];
        uint64 target = uint64(block.number + GHOST_SETTLE_DELAY);
        c.pending = true;
        c.worldId = worldId;
        c.day = d;
        c.targetBlock = target;
        c.maxTicks = s.maxTicks;
        c.family = DailyMazeLib.familyOf(s);
        c.stake = stake;
        c.ghostId = ghost;
        c.frozenId = frozenId;
        emit DailyWagerCommitted(msg.sender, worldId, d, slot, stake, ghost, target);
    }

    /// SETTLE `player`'s DAILY wager. PERMISSIONLESS (no reveal: the only
    /// hidden input is the future blockhash), so a player who would lose cannot
    /// stall the result away; the payout always lands on the player.
    ///
    /// The race: the frozen clone (car 0) vs the committed ghost (car 1) on the
    /// track DRAWN NOW (_wagerTrack), DailyRaceLib cfg (head-to-head, contact
    /// on, Lane Blotto, bud eps 4 vs ghost eps 3, noLearnMask 3 freezes both
    /// duel brains, training off freezes both movement brains, the world's
    /// mode), seed uint32(k), k = keccak(blockhash(target), player, world,
    /// day); the win is the daily ghost criterion (DailyRaceLib.score
    /// beatGhost: finish ahead on a racing world). An AGED-OUT target
    /// (blockhash == 0, > 256 blocks: ~51 min at 12 s) is FORFEITED: no race,
    /// no payout, the stake stays burned, NOT re-armed (a re-arm is a free
    /// reroll once the target's outcome is public; research/wager-house-edge.md
    /// §1.2).
    function settleDailyWager(address player) external returns (bool settled, bool won) {
        Wager storage c = dailyWagers[player];
        if (!c.pending) revert NoGhostCommit();
        if (block.number <= c.targetBlock) revert SeedNotReady();
        uint256 payout = _settle(c, player);
        won = payout != 0;
        delete dailyWagers[player];
        if (won) token.mint(player, payout);
        return (true, won);
    }

    /// The settle race + its event: k = keccak(blockhash(target), player,
    /// world, day); the track drawn from k (_wagerTrack); the frozen clone
    /// (car 0) vs the committed ghost (car 1) with seed uint32(k). An AGED-OUT
    /// target (blockhash == 0) forfeits: no race, no track, no payout. Returns
    /// the payout (0 = loss). (Split this way for via_ir's stack limit.)
    function _settle(Wager storage c, address player) internal returns (uint256 payout) {
        bytes32 bh = blockhash(c.targetBlock);
        if (bh == bytes32(0)) {
            emit DailyWagerSettled(player, c.worldId, c.day, c.stake, false, 0, 0, true, 0);
            return 0;
        }
        bytes32 k = keccak256(abi.encodePacked(bh, player, c.worldId, c.day));
        uint256 track = _wagerTrack(c.worldId, c.family, k);
        if (_wagerRace(c, track, uint32(uint256(k)))) {
            payout = c.stake * WAGER_WIN_MULT;
            wagerMintedTotal += payout;
        }
        emit DailyWagerSettled(player, c.worldId, c.day, c.stake, payout != 0, payout, uint32(uint256(k)), false, track);
    }

    /// The wager race: the frozen clone (car 0) vs the committed ghost (car 1)
    /// on the settle-drawn `track`; the win is DailyRaceLib.score's beatGhost.
    function _wagerRace(Wager storage c, uint256 track, uint32 seed) internal returns (bool won) {
        uint256[] memory ids = new uint256[](2);
        ids[0] = c.frozenId;
        ids[1] = c.ghostId;
        (, won,) = _dailyRace(ids, track, seed, c.maxTicks, campaign.worldMode(c.worldId));
    }

    /// One daily race, SOLO (ids.length 1: claimDaily) or HEAD-TO-HEAD vs a
    /// ghost (ids.length 2: the wager): DailyRaceLib cfg (the world's frozen
    /// creator mode applied unconditionally — a zero spec is a byte-exact
    /// no-op — under the world's pinned rules version) and DailyRaceLib.score.
    /// Shared by both callers so via_ir keeps it one out-of-line frame (inlined
    /// into the settle it exceeds the stack limit).
    function _dailyRace(
        uint256[] memory ids,
        uint256 track,
        uint32 seed,
        uint16 maxTicks,
        WorldRegistry.ModeSpec memory m
    ) internal returns (bool achieved, bool beatGhost, uint16 steps) {
        bool h2h = ids.length == 2;
        bool anyNN = engine.brainKind(ids[0]) != 0 || (h2h && engine.brainKind(ids[1]) != 0);
        QRaceEngine.RaceCfg memory cfg = DailyRaceLib.raceCfg(seed, maxTicks, h2h, anyNN, m);
        (uint8 rank, bool fin, uint16 st) = CampaignLib.race(engine, CampaignLib.rulesOf(m), msg.sender, ids, track, cfg);
        steps = st;
        (achieved, beatGhost) = DailyRaceLib.score(engine, msg.sender, m, rank, fin, h2h);
    }

    /// The settle-time track: a FRESH DRAW of the world's daily family keyed by
    /// `k` (WorldDailyMaze.draw: the daily roll's candidate rule, attempt seeds
    /// derived from k). A world whose daily is a generic maze spec draws from
    /// its CURRENT spec; a world with no spec, or a draw with no valid
    /// candidate, races a rung picked by k (still unknown at commit).
    function _wagerTrack(uint32 wid, uint8 family, bytes32 k) internal returns (uint256) {
        if (address(dailyMaze) != address(0)) {
            DailyMazeSpec memory s;
            if (family != 0) {
                s.w = DailyMazeLib.FAMILY_W;
                s.h = family;
            } else {
                s = _mazeSpec[wid];
            }
            if (s.w != 0) {
                (bool ok, uint256 t) = dailyMaze.draw(s, k);
                if (ok) return t;
            }
        }
        // the rungs only (worldInfo's FIRST return; decoding the whole 7-tuple
        // here pushes the inlined settle past via_ir's stack limit)
        (bool okc, bytes memory ret) = address(campaign).staticcall(abi.encodeCall(IWorldCampaignView.worldInfo, (wid)));
        if (!okc) revert BadWorld();
        uint256[] memory rungs = abi.decode(ret, (uint256[]));
        if (rungs.length == 0) revert BadWorld();
        return rungs[uint256(k) % rungs.length];
    }
}
