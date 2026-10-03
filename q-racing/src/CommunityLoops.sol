// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {QRaceEngine} from "./QRaceEngine.sol";
import {WorldRegistry} from "./WorldRegistry.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {CampaignLib} from "./CampaignLib.sol";
import {IWorldRegistryRead, ICampaignBuds, IInvertedGhostHook} from "./CommunityCampaign.sol";
import {WorldDailyMaze} from "./WorldDailyMaze.sol";
import {DailyMazeSpec, DG_WORLD, DG_BRAIN} from "./DailyMazeSpec.sol";
import {DailyRaceLib} from "./DailyRaceLib.sol";

/// CommunityCampaign's IG hook address (its public SET-ONCE var).
interface ICCInvertedGhostRef {
    function invertedGhost() external view returns (address);
}

/// @title CommunityLoops — creator-chosen, FEE/DEPOSIT-FUNDED dailies for community worlds
/// @notice Owner rulings 2026-09-27 / 2026-09-28 / 2026-10-03: a community
///         world's creator chooses DAILIES at world CREATION (WorldRegistry.
///         DailiesTerms — immutable: fee asset CDT|BYTES, bud fee, owner share
///         and the payout parameters): a NORMAL world's creator, or an
///         Inverted-Ghost OPEN world's poster (the CHALLENGE daily). IG ENTRY
///         worlds have NO dailies of their own (owner ruling 2026-10-03: entries
///         are track cohorts for beating the IG) — registry.dailiesWorld(entry)
///         is the open world, so an entry's fees, deposits and daily claims all
///         land on the IG world's challenge daily. Community worlds
///         must NEVER mint BYTES (unlimited free buds would make any faucet a
///         sybil farm — CommunityCampaign header), so the daily reward is paid
///         ONLY out of the world's own pot:
///
///             bud fee (measured receipt) -> ownerFeeBps to the world creator (pull)
///                                        -> the rest into the world's DAILIES POT
///             fund(world, amount)        -> anyone may top up the pot (no cut)
///             daily achiever             <- a bounded slice of the pot
///
///         For ANY entry of an Inverted-Ghost world, bud fees go to the IG
///         WINNER'S pot while the challenge is live (InvertedGhost.onBud) and
///         switch to the IG world's CHALLENGE-DAILY pot once it is won (the
///         poster's dailies bud fee, charged here; without dailies the IG takes
///         only the poster's owner share); deposits always come here (never the
///         winner's pot).
///
///         This is WorldLoops' daily (src/WorldLoops.sol claimDaily — one eval
///         race on a rung rotated by the day index, achieved = finish / >=1 event,
///         once per wallet per world per day) re-pointed at CommunityCampaign buds
///         and a self-funded pot. WorldLoops itself is NOT touched.
///
/// PAYOUT FORMULA (creator-set at creation, bounded, first-come):
///   - the day's BUDGET is fixed at the day's first achieving claim:
///       budget = pot * budgetBps / BPS
///   - each achieving wallet (one per world per day) is paid
///       pay = min(pot * claimBps / BPS, claimCap (0 = none), budgetRemaining)
///     The pot decays geometrically and never empties in a day; with claimCap =
///     budFee a sybil wallet (which paid a bud fee) earns back at most one bud
///     fee per day. (The 2026-09-27 constants were claimBps 100, claimCap =
///     budFee, budgetBps 1_000.)
///   - achieved-but-unpaid (budget spent) still consumes the wallet's day.
///
/// ANTI-RUG: all terms are fixed at world creation; there is no toggle and the
/// creator has no withdrawal path for the pot (only their accrued owner share).
///
/// DAILIES v2 (2026-09-28; research/inverted-ghost.md §9): the terms also fix
/// the daily RACE — DailiesTerms.maze (a fresh maze per day in the world's own
/// style, rolled by WorldDailyMaze from (world, day); w == 0 keeps the legacy
/// rung rotation), ghostKind (NONE | WORLD = an IG world's posted BRAIN ghost |
/// BRAIN = a frozen snapshot of a creator's bud, taken ONCE via
/// snapshotDailyGhost) and ghostMultBps. With a ghost the daily is head-to-head
/// (contact on, Lane Blotto, DailyRaceLib); the BASE tier pays the formula
/// above, the GHOST tier (beat the ghost / strictly more events) pays the same
/// formula scaled by ghostMultBps (claimCap scaled too), IN TOTAL — claiming it
/// after the base pays the difference. Each tier once per wallet per dailies
/// world per day; still paid only from the pot (nothing minted).
///
/// 2026-09-29 (research/inverted-ghost.md §9.2):
///   - CHALLENGE DAILY: an open (IG) world may carry dailies terms; its daily is
///     claimed with a bud from ANY of its entries (claimChallengeDaily, or
///     claimDaily(entry) — an entry's dailies world is its open world), races
///     the open world's maze (required) vs the IG's BRAIN ghost (DG_WORLD), and
///     pays from the open world's own pot — deposits, plus every entry bud's
///     fee once the IG is won (2026-10-03). One once-per-tier-per-wallet-per-day
///     ledger for the whole challenge.
///   - TIME TARGET (targetMultBps): the base tier only counts within
///     targetMultBps x the day's track optimalTicks. Racing worlds only.
///   - LEADERBOARD add-on (lbShareBps, lbTopN): ON TOP of the flat daily —
///     lbShareBps of the day's budget is carved out at the day's first
///     achiever for the day's top-N finish times (ties split), pulled after
///     the day closes (claimLeaderboard); what is unclaimed after
///     LB_CLAIM_DAYS rolls back to the pot (sweepLeaderboard, permissionless).
contract CommunityLoops {
    using SafeERC20 for IERC20;

    uint256 public constant BPS = 10_000;
    uint8 public constant EVAL_EPS = 4;               // production nerves (WorldLoops.EVAL_EPS)
    uint8 public constant FEE_CDT = 0;
    uint8 public constant FEE_BYTES = 1;

    QRaceEngine public immutable engine;
    IWorldRegistryRead public immutable registry;
    ICampaignBuds public immutable campaign; // CommunityCampaign (the only onBud caller)
    IERC20 public immutable cdt;
    IERC20 public immutable bytesToken;

    /// Per DAILIES WORLD (registry.dailiesWorld: every world is its own, except
    /// an IG entry, which resolves to its open world).
    mapping(uint32 => uint256) public pool;                                      // world => pot
    mapping(uint32 => uint256) public ownerOwed;                                 // world => owner share (pull)
    mapping(uint32 => uint256) public ownerEarned;                               // world => lifetime owner share
    mapping(uint32 => mapping(uint32 => bool)) public dayOpened;                 // day => world
    mapping(uint32 => mapping(uint32 => uint256)) public dayBudgetLeft;          // day => world
    mapping(uint32 => mapping(uint32 => mapping(address => bool))) public dailyClaimed; // day => world => wallet

    uint256 private _lock = 1;

    // --- dailies v2: maze + ghost tier -------------------------------------
    uint8 public constant MAZE_SPACE = 2; // WorldDailyMaze seed space (campaign = 1)
    address public immutable deployer;
    WorldDailyMaze public dailyMaze; // SET-ONCE by the deployer
    mapping(uint32 => uint256) public dailyGhostCar; // dailies world => DG_BRAIN snapshot carId
    mapping(uint32 => mapping(uint32 => mapping(address => bool))) public dailyGhostClaimed; // day => world => wallet
    mapping(uint32 => mapping(uint32 => mapping(address => uint256))) public dailyPaid;   // day => world => wallet

    // --- creator options (2026-09-29; research/inverted-ghost.md §9.2) -------
    /// TIME TARGET: day => dailies world => the day's target in ticks + 1
    /// (0 = not computed yet); computed once per day from the day's track.
    mapping(uint32 => mapping(uint32 => uint16)) internal _targetPlus1;
    /// LEADERBOARD add-on (on top of the flat daily). Per day per dailies
    /// world: the reserve carved from the day's budget at its first achiever,
    /// the pruned sorted list of the best DISTINCT keys (key = finish ticks,
    /// lower is better) with a wallet count per key, and each wallet's best
    /// key (0 = none). Paid pull-style after the day closes; sweepLeaderboard
    /// returns what was not claimed within LB_CLAIM_DAYS to the pot.
    uint32 public constant LB_CLAIM_DAYS = 7;
    struct Board {
        uint256 reserve;
        uint256 claimed;
        bool swept;
        uint32[] keys;
    }
    mapping(uint32 => mapping(uint32 => Board)) internal _boards;                          // day => world
    mapping(uint32 => mapping(uint32 => mapping(uint32 => uint16))) public lbCount;       // day => world => key
    mapping(uint32 => mapping(uint32 => mapping(address => uint32))) public lbKey;        // day => world => wallet
    mapping(uint32 => mapping(uint32 => mapping(address => bool))) public lbClaimed;      // day => world => wallet

    error NotWorldOwner();
    error NoDailies();
    error OpenWorld();
    error NotCampaign();
    error NoBud();
    error BadSlot();
    error NothingToClaim();
    error Reentrant();
    error NotDeployer();
    error AlreadySet();
    error NoDailyMaze();
    error NotBrainGhost();
    error NotEntryOf();
    error DayNotClosed();
    error Swept();

    event BudFeePaid(uint32 indexed worldId, address indexed player, uint256 received, uint256 ownerCut);
    event Funded(uint32 indexed worldId, address indexed from, uint256 received);
    event DailyRun(
        address indexed player, uint32 indexed worldId, uint8 slot, uint32 day, uint256 track, bool achieved, uint256 paid
    );
    event OwnerFeeClaimed(uint32 indexed worldId, address indexed owner, uint256 amount);
    event DailyGhostSnapshot(uint32 indexed worldId, uint256 ghostCarId, uint256 sourceCarId);
    /// A head-to-head daily's ghost result; `paid` = pot paid by this claim.
    event DailyGhostRun(address indexed player, uint32 indexed worldId, uint32 day, uint256 ghostCarId, bool beatGhost, uint256 paid);
    /// A timed daily's result: finish ticks (0 = DNF) vs the day's target.
    event DailyTimed(address indexed player, uint32 indexed worldId, uint32 day, uint16 ticks, uint16 targetTicks);
    event LeaderboardClaimed(uint32 indexed worldId, uint32 indexed day, address indexed player, uint256 amount);
    event LeaderboardSwept(uint32 indexed worldId, uint32 indexed day, uint256 returned);

    modifier nonReentrant() {
        if (_lock != 1) revert Reentrant();
        _lock = 2;
        _;
        _lock = 1;
    }

    constructor(QRaceEngine _engine, IWorldRegistryRead _registry, ICampaignBuds _campaign, IERC20 _cdt, IERC20 _bytes) {
        engine = _engine;
        registry = _registry;
        campaign = _campaign;
        cdt = _cdt;
        bytesToken = _bytes;
        deployer = msg.sender;
    }

    /// SET-ONCE by the deployer: the shared daily-maze roller (this contract
    /// must be one of its rollers).
    function setDailyMaze(WorldDailyMaze m) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (address(dailyMaze) != address(0)) revert AlreadySet();
        dailyMaze = m;
    }

    function today() public view returns (uint32) {
        return uint32(block.timestamp / 1 days);
    }

    function _token(uint8 asset) internal view returns (IERC20) {
        return asset == FEE_BYTES ? bytesToken : cdt;
    }

    /// Pull `amount` of `t` from `from`; returns the MEASURED receipt.
    function _pull(IERC20 t, address from, uint256 amount) internal returns (uint256 received) {
        uint256 b0 = t.balanceOf(address(this));
        t.safeTransferFrom(from, address(this), amount);
        received = t.balanceOf(address(this)) - b0; // measured (defense in depth)
    }

    // ---------------------------------------------------------------- fees
    /// Called by CommunityCampaign on every bud the Inverted Ghost did not
    /// handle (normal worlds; entry worlds of a WON IG with a challenge daily,
    /// or of an unposted open world). Charges the dailies world's bud fee — an
    /// entry's dailies world is its OPEN world — no-op when it has no dailies
    /// or a zero fee. The owner share accrues to that world's creator (the IG
    /// poster for an open world).
    function onBud(uint32 worldId, address player) external nonReentrant {
        if (msg.sender != address(campaign)) revert NotCampaign();
        uint32 dw = registry.dailiesWorld(worldId);
        WorldRegistry.DailiesTerms memory d = registry.dailiesOf(dw);
        if (!d.enabled || d.budFee == 0) return;
        uint256 received = _pull(_token(d.feeAsset), player, d.budFee);
        uint256 ownerCut = received * d.ownerFeeBps / BPS;
        ownerOwed[dw] += ownerCut;
        ownerEarned[dw] += ownerCut;
        pool[dw] += received - ownerCut;
        emit BudFeePaid(dw, player, received, ownerCut);
    }

    /// PERMISSIONLESS top-up of a world's dailies pot (in the world's asset;
    /// no owner cut). For an IG world this is always the dailies pot, never the
    /// winner's pot.
    function fund(uint32 worldId, uint256 amount) external nonReentrant returns (uint256 received) {
        uint32 dw = registry.dailiesWorld(worldId);
        WorldRegistry.DailiesTerms memory d = registry.dailiesOf(dw);
        if (!d.enabled) revert NoDailies();
        received = _pull(_token(d.feeAsset), msg.sender, amount);
        pool[dw] += received;
        emit Funded(dw, msg.sender, received);
    }

    /// The world creator pulls their accrued owner share.
    function claimOwnerFee(uint32 worldId) external nonReentrant returns (uint256 amount) {
        uint32 dw = registry.dailiesWorld(worldId);
        (address creator,,,,,,,) = registry.worldSpec(dw);
        if (creator != msg.sender) revert NotWorldOwner();
        amount = ownerOwed[dw];
        if (amount == 0) revert NothingToClaim();
        ownerOwed[dw] = 0;
        _token(registry.dailiesOf(dw).feeAsset).safeTransfer(msg.sender, amount);
        emit OwnerFeeClaimed(dw, msg.sender, amount);
    }

    // --------------------------------------------------------------- daily
    /// The world's DAILY: YOUR bud at `slot` runs ONE eval race (weights
    /// untouched) with the world's ModeSpec on TODAY'S track — the dailies
    /// world's rolled maze (terms.maze), else a rung rotated by the day index —
    /// HEAD-TO-HEAD against the world's daily ghost when it has one
    /// (dailyGhostOf), else solo. Base tier = finish (racing) / >= 1 tallied
    /// event (EVENT_COUNT); ghost tier = beat the ghost / strictly more events.
    /// Each tier is paid once per wallet per dailies world per day, per the
    /// header formula. The seed is a pure function of (world, day, track) —
    /// re-running the same day reproduces the race; the bud's brain is the
    /// differentiator.
    /// An ENTRY's dailies world is its open world: claimDaily(entry, slot) IS
    /// the challenge daily (== claimChallengeDaily(parent, entry, slot)).
    function claimDaily(uint32 worldId, uint8 slot) external nonReentrant returns (bool achieved, uint256 paid) {
        (bool open,) = registry.worldKind(worldId);
        if (open) revert OpenWorld(); // no buds live in an open world: claim with an entry's bud
        return _claim(registry.dailiesWorld(worldId), worldId, slot);
    }

    /// The CHALLENGE daily of an open (Inverted-Ghost) world (owner ruling
    /// 2026-09-29; research/inverted-ghost.md §9.2): shared across the
    /// challenge — YOUR bud at `slot` of ANY entry world whose parent is
    /// `openWorldId` races the open world's daily maze (its DailiesTerms), vs
    /// the IG's BRAIN ghost if the terms chose DG_WORLD (TIME_BAR / SCRIPTED:
    /// solo), paid from the open world's own pot. Once per tier per wallet per
    /// day for the whole challenge (entries have no dailies of their own).
    function claimChallengeDaily(uint32 openWorldId, uint32 entryWorldId, uint8 slot)
        external
        nonReentrant
        returns (bool achieved, uint256 paid)
    {
        (bool open,) = registry.worldKind(openWorldId);
        (, uint32 parent) = registry.worldKind(entryWorldId);
        if (!open || parent != openWorldId) revert NotEntryOf();
        return _claim(openWorldId, entryWorldId, slot);
    }

    /// One daily claim: the bud (msg.sender, budWorld, slot) races dailies
    /// world `dw`'s day (dw's maze, ModeSpec and ghost; the pot and the
    /// once-per-tier-per-day ledger are dw's).
    function _claim(uint32 dw, uint32 budWorld, uint8 slot) internal returns (bool achieved, uint256 paid) {
        WorldRegistry.DailiesTerms memory d = registry.dailiesOf(dw);
        if (!d.enabled) revert NoDailies();
        if (slot >= 9) revert BadSlot();
        (bool exists,,,, uint256 carId) = campaign.budInfo(msg.sender, budWorld, slot);
        if (!exists) revert NoBud();
        uint32 day = today();
        uint256 ghost = dailyGhostOf(dw);
        (bool ok, uint256 track, bool beat, uint16 steps) = _runDaily(dw, d, carId, ghost, day);
        achieved = ok;
        // TIME TARGET (creator option): the base tier only counts within
        // targetMultBps x the day's optimal time; the ghost tier is its own bar
        if (d.targetMultBps != 0) {
            uint16 tgt = _target(dw, d.targetMultBps, track, day);
            achieved = ok && steps <= tgt;
            emit DailyTimed(msg.sender, dw, day, ok ? steps : 0, tgt);
        }

        // one paid claim per TIER per wallet per DAILIES WORLD per day (each
        // dailies world — a normal world, or an open world's challenge daily
        // shared by all its entries — has its own pot and daily slot); the
        // ghost tier includes the base
        if (beat && !dailyGhostClaimed[day][dw][msg.sender]) {
            dailyGhostClaimed[day][dw][msg.sender] = true;
            dailyClaimed[day][dw][msg.sender] = true;
            paid = _payout(d, dw, day, d.ghostMultBps, dailyPaid[day][dw][msg.sender]);
        } else if (achieved && !dailyClaimed[day][dw][msg.sender]) {
            dailyClaimed[day][dw][msg.sender] = true;
            paid = _payout(d, dw, day, uint16(BPS), 0);
        }
        if (paid != 0) {
            dailyPaid[day][dw][msg.sender] += paid;
            _token(d.feeAsset).safeTransfer(msg.sender, paid);
        }
        // LEADERBOARD add-on: every achieving run (re-runs included) enters the
        // wallet's best finish time for the day
        if (achieved && d.lbTopN != 0) {
            _openDay(d, dw, day);
            _lbEnter(dw, day, d.lbTopN, steps);
        }
        emit DailyRun(msg.sender, dw, slot, day, track, achieved, paid);
        if (ghost != 0) emit DailyGhostRun(msg.sender, dw, day, ghost, beat, paid);
    }

    /// One eval race on today's track with the world's ModeSpec, vs the ghost
    /// if any (DailyRaceLib: solo cfg == the legacy CampaignLib.trialCfg).
    function _runDaily(uint32 dw, WorldRegistry.DailiesTerms memory d, uint256 carId, uint256 ghost, uint32 day)
        internal
        returns (bool achieved, uint256 track, bool beat, uint16 steps)
    {
        uint16 maxTicks;
        (track, maxTicks) = _dailyTrack(dw, d.maze, day);
        (, WorldRegistry.ModeSpec memory m) = registry.worldModeSpec(dw);
        uint256[] memory ids = new uint256[](ghost != 0 ? 2 : 1);
        ids[0] = carId;
        if (ghost != 0) ids[1] = ghost;
        uint32 seed = uint32(uint256(keccak256(abi.encodePacked("CL.daily", dw, day, track))));
        bool anyNN = engine.brainKind(carId) != 0 || (ghost != 0 && engine.brainKind(ghost) != 0);
        uint8 rank;
        bool fin;
        // under the world's pinned rules version (v1: the unchanged runRace)
        (rank, fin, steps) = CampaignLib.race(
            engine,
            CampaignLib.rulesOf(m),
            msg.sender,
            ids,
            track,
            DailyRaceLib.raceCfg(seed, maxTicks, ghost != 0, anyNN, m)
        );
        (achieved, beat) = DailyRaceLib.score(engine, msg.sender, m, rank, fin, ghost != 0);
    }

    /// The day's time target in ticks: ceil(optimalTicks(today's track) x
    /// multBps / BPS), computed once per (day, dailies world). An unfinishable
    /// start (optimalTicks == max) makes any finish meet it.
    function _target(uint32 dw, uint16 multBps, uint256 track, uint32 day) internal returns (uint16 tgt) {
        uint16 t1 = _targetPlus1[day][dw];
        if (t1 != 0) return t1 - 1;
        (uint8 w, uint8 h,, bytes memory tiles,, bytes memory starts) = engine.trackManager().getTrack(track);
        uint256 b = (uint256(CampaignLib.optimalTicks(w, h, tiles, starts)) * multBps + BPS - 1) / BPS;
        tgt = b >= type(uint16).max - 1 ? type(uint16).max - 1 : uint16(b);
        _targetPlus1[day][dw] = tgt + 1;
    }

    /// Today's track: the dailies world's rolled maze, else (no spec / no
    /// roller / no valid maze today) the legacy rung rotation of `worldId`.
    /// An open world has no rungs: no maze today = no challenge daily today.
    function _dailyTrack(uint32 dw, DailyMazeSpec memory s, uint32 day)
        internal
        returns (uint256 track, uint16 maxTicks)
    {
        if (s.w != 0 && address(dailyMaze) != address(0)) {
            (bool ok, uint256 t) = dailyMaze.roll(MAZE_SPACE, dw, s);
            if (ok) return (t, s.maxTicks);
        }
        (, uint256[] memory rungs,,,,,,) = registry.worldSpec(dw);
        if (rungs.length == 0) revert NoDailyMaze();
        track = rungs[uint256(day) % rungs.length];
    }

    /// PERMISSIONLESS: roll today's maze for `worldId`'s dailies world (the
    /// first caller of the day pays the gas; claimDaily rolls it otherwise).
    function rollDaily(uint32 worldId) external returns (bool ok, uint256 trackId) {
        uint32 dw = registry.dailiesWorld(worldId);
        DailyMazeSpec memory s = registry.dailiesOf(dw).maze;
        if (s.w == 0 || address(dailyMaze) == address(0)) revert NoDailyMaze();
        return dailyMaze.roll(MAZE_SPACE, dw, s);
    }

    /// The ghost `worldId`'s daily races (0 = solo, base tier only):
    /// DG_BRAIN -> the creator's snapshot (0 until taken); DG_WORLD (OPEN
    /// worlds only — an entry resolves to its open world) -> the IG's posted
    /// BRAIN ghost (a TIME_BAR / SCRIPTED / unposted IG has no car to race:
    /// scripts are track-specific, see DailyMazeLib).
    function dailyGhostOf(uint32 worldId) public view returns (uint256) {
        uint32 dw = registry.dailiesWorld(worldId);
        uint8 k = registry.dailiesOf(dw).ghostKind;
        if (k == DG_BRAIN) return dailyGhostCar[dw];
        if (k == DG_WORLD) {
            address ig = ICCInvertedGhostRef(address(campaign)).invertedGhost();
            if (ig == address(0)) return 0;
            (bool posted, uint8 kind, uint256 id,) = IInvertedGhostHook(ig).ghostTrialOf(dw);
            return posted && kind == CampaignLib.GHOST_BRAIN ? id : 0;
        }
        return 0;
    }

    /// "CL.dghost" keccak domain — disjoint from every other engine carId family.
    function dailyGhostCarIdOf(uint32 dailiesWorld_) public pure returns (uint256) {
        return uint256(keccak256(abi.encodePacked("CL.dghost", dailiesWorld_)));
    }

    /// DG_BRAIN worlds: the CREATOR snapshots one of their community buds (any
    /// community world) as the daily ghost — an exact frozen clone (mutate 0,
    /// inherit 100) bound to the world's rules version. SET-ONCE: the ghost can
    /// never be swapped after players have raced it; until it is taken the
    /// daily runs solo (base tier only).
    function snapshotDailyGhost(uint32 worldId, uint32 srcWorldId, uint8 srcSlot) external nonReentrant {
        uint32 dw = registry.dailiesWorld(worldId);
        (address creator,,,,,,,) = registry.worldSpec(dw);
        if (creator != msg.sender) revert NotWorldOwner();
        if (registry.dailiesOf(dw).ghostKind != DG_BRAIN) revert NotBrainGhost();
        if (dailyGhostCar[dw] != 0) revert AlreadySet();
        if (srcSlot >= 9) revert BadSlot();
        (bool exists,,,, uint256 src) = campaign.budInfo(msg.sender, srcWorldId, srcSlot);
        if (!exists) revert NoBud();
        uint256 g = dailyGhostCarIdOf(dw);
        (, WorldRegistry.ModeSpec memory m) = registry.worldModeSpec(dw);
        CampaignLib.bindTo(engine, g, CampaignLib.rulesOf(m));
        CampaignLib.cloneFrozen(engine, src, g, uint32(g));
        dailyGhostCar[dw] = g;
        emit DailyGhostSnapshot(dw, g, src);
    }

    /// The per-claim payout formula (pure, for UIs and tests): claimBps of the
    /// current pot, capped at claimCap (0 = no absolute cap) and at the day's
    /// remaining budget.
    function payoutFor(uint256 pot, uint16 claimBps, uint256 claimCap, uint256 budgetLeft)
        public
        pure
        returns (uint256 pay)
    {
        pay = pot * claimBps / BPS;
        if (claimCap != 0 && pay > claimCap) pay = claimCap;
        if (pay > budgetLeft) pay = budgetLeft;
    }

    /// The TIER payout formula (pure, for UIs and tests): the base formula's
    /// slice and cap scaled by `multBps` (BPS = the base tier), minus what the
    /// wallet was already paid today (`already`), capped at the day's budget.
    /// tierPayoutFor(pot, claimBps, claimCap, BPS, 0, left) == payoutFor(...).
    function tierPayoutFor(
        uint256 pot,
        uint16 claimBps,
        uint256 claimCap,
        uint16 multBps,
        uint256 already,
        uint256 budgetLeft
    ) public pure returns (uint256 pay) {
        uint256 want = pot * claimBps / BPS * multBps / BPS;
        if (claimCap != 0) {
            uint256 cap = claimCap * multBps / BPS;
            if (want > cap) want = cap;
        }
        pay = want > already ? want - already : 0;
        if (pay > budgetLeft) pay = budgetLeft;
    }

    /// The day's budget is fixed at its first achiever: pot x budgetBps. The
    /// LEADERBOARD add-on's share of it (lbShareBps) is carved out of the pot
    /// now and held apart until claimed / swept back; the flat daily keeps
    /// the rest (it is never replaced).
    function _openDay(WorldRegistry.DailiesTerms memory d, uint32 dw, uint32 day) internal {
        if (dayOpened[day][dw]) return;
        dayOpened[day][dw] = true;
        uint256 pot = pool[dw];
        uint256 budget = pot * d.budgetBps / BPS;
        uint256 lb = budget * d.lbShareBps / BPS;
        if (lb != 0) {
            _boards[day][dw].reserve = lb;
            pool[dw] = pot - lb;
        }
        dayBudgetLeft[day][dw] = budget - lb;
    }

    function _payout(WorldRegistry.DailiesTerms memory d, uint32 dw, uint32 day, uint16 multBps, uint256 already)
        internal
        returns (uint256 pay)
    {
        _openDay(d, dw, day);
        uint256 pot = pool[dw];
        uint256 left = dayBudgetLeft[day][dw];
        pay = tierPayoutFor(pot, d.claimBps, d.claimCap, multBps, already, left);
        if (pay != 0) {
            dayBudgetLeft[day][dw] = left - pay;
            pool[dw] = pot - pay;
        }
    }

    // ---------------------------------------------------------- leaderboard
    /// Enter msg.sender's finish `steps` (lower is better) for (day, dw) if it
    /// improves their best. The board keeps only the DISTINCT times that can
    /// still reach the top n (fewer than n wallets strictly ahead) with a
    /// wallet count on each — bounded to n entries. A time's "wallets ahead"
    /// never decreases, so a pruned time can never re-enter.
    function _lbEnter(uint32 dw, uint32 day, uint8 n, uint16 steps) internal {
        uint32 key = steps; // >= 1 for any finish
        uint32 old = lbKey[day][dw][msg.sender];
        if (old != 0 && old <= key) return;
        lbKey[day][dw][msg.sender] = key;
        uint32[] storage ks = _boards[day][dw].keys;
        mapping(uint32 => uint16) storage cnt = lbCount[day][dw];
        if (old != 0 && cnt[old] != 0 && --cnt[old] == 0) _lbRemove(ks, old);
        if (cnt[key]++ == 0) {
            ks.push(key); // insert sorted (ascending)
            uint256 i = ks.length - 1;
            while (i != 0 && ks[i - 1] > key) {
                ks[i] = ks[i - 1];
                i--;
            }
            ks[i] = key;
        }
        uint256 ahead;
        for (uint256 i; i < ks.length; i++) {
            if (ahead >= n) {
                while (ks.length > i) {
                    cnt[ks[ks.length - 1]] = 0;
                    ks.pop();
                }
                break;
            }
            ahead += cnt[ks[i]];
        }
    }

    function _lbRemove(uint32[] storage ks, uint32 key) internal {
        uint256 l = ks.length;
        for (uint256 i; i < l; i++) {
            if (ks[i] == key) {
                for (uint256 j = i; j + 1 < l; j++) ks[j] = ks[j + 1];
                ks.pop();
                return;
            }
        }
    }

    /// `player`'s leaderboard share of (worldId's dailies world, day): the
    /// reserve is split into lbTopN equal places; wallets tied on a time split
    /// the places their group covers (a tie straddling the cut shares the
    /// places left). 0 outside the top N.
    function lbShareOf(uint32 worldId, uint32 day, address player) public view returns (uint256) {
        uint32 dw = registry.dailiesWorld(worldId);
        uint32 key = lbKey[day][dw][player];
        uint256 n = registry.dailiesOf(dw).lbTopN;
        if (key == 0 || n == 0) return 0;
        uint256 group = lbCount[day][dw][key];
        if (group == 0) return 0; // pruned
        uint32[] storage ks = _boards[day][dw].keys;
        uint256 ahead;
        for (uint256 i; i < ks.length && ks[i] < key; i++) ahead += lbCount[day][dw][ks[i]];
        if (ahead >= n) return 0;
        uint256 places = ahead + group > n ? n - ahead : group;
        return _boards[day][dw].reserve * places / n / group;
    }

    /// Pull a leaderboard share after the day closes (before the sweep).
    function claimLeaderboard(uint32 worldId, uint32 day) external nonReentrant returns (uint256 amount) {
        uint32 dw = registry.dailiesWorld(worldId);
        if (day >= today()) revert DayNotClosed();
        Board storage b = _boards[day][dw];
        if (b.swept) revert Swept();
        amount = lbShareOf(dw, day, msg.sender);
        if (amount == 0 || lbClaimed[day][dw][msg.sender]) revert NothingToClaim();
        lbClaimed[day][dw][msg.sender] = true;
        b.claimed += amount;
        _token(registry.dailiesOf(dw).feeAsset).safeTransfer(msg.sender, amount);
        emit LeaderboardClaimed(dw, day, msg.sender, amount);
    }

    /// PERMISSIONLESS, once the claim window (LB_CLAIM_DAYS) has passed: the
    /// day's unclaimed reserve (unfilled places, dust, unclaimed shares) rolls
    /// back into the pot.
    function sweepLeaderboard(uint32 worldId, uint32 day) external nonReentrant returns (uint256 back) {
        uint32 dw = registry.dailiesWorld(worldId);
        if (today() <= day + LB_CLAIM_DAYS) revert DayNotClosed();
        Board storage b = _boards[day][dw];
        if (b.swept) revert Swept();
        b.swept = true;
        back = b.reserve - b.claimed;
        pool[dw] += back;
        emit LeaderboardSwept(dw, day, back);
    }

    /// The day's board: its reserve, claimed so far, swept flag, and the best
    /// distinct times (ascending) with the wallet count on each.
    function leaderboardOf(uint32 worldId, uint32 day)
        external
        view
        returns (uint256 reserve, uint256 claimed, bool swept, uint32[] memory keys, uint16[] memory counts)
    {
        uint32 dw = registry.dailiesWorld(worldId);
        Board storage b = _boards[day][dw];
        keys = b.keys;
        counts = new uint16[](keys.length);
        for (uint256 i; i < keys.length; i++) counts[i] = lbCount[day][dw][keys[i]];
        return (b.reserve, b.claimed, b.swept, keys, counts);
    }

    /// The day's time target in ticks (0 = not computed yet / no target).
    function dailyTargetOf(uint32 worldId, uint32 day) external view returns (uint16) {
        uint16 t1 = _targetPlus1[day][registry.dailiesWorld(worldId)];
        return t1 == 0 ? 0 : t1 - 1;
    }

    // ---------------------------------------------------------------- views
    /// The dailies state of `worldId` (resolved to its dailies world).
    function dailyInfo(uint32 worldId)
        external
        view
        returns (uint32 dailiesWorld, WorldRegistry.DailiesTerms memory terms, uint256 pot, uint256 owed, uint256 earned)
    {
        dailiesWorld = registry.dailiesWorld(worldId);
        terms = registry.dailiesOf(dailiesWorld);
        return (dailiesWorld, terms, pool[dailiesWorld], ownerOwed[dailiesWorld], ownerEarned[dailiesWorld]);
    }
}
