// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {QRaceEngine} from "./QRaceEngine.sol";
import {WorldRegistry} from "./WorldRegistry.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {CampaignLib} from "./CampaignLib.sol";
import {IWorldRegistryRead, ICampaignBuds} from "./CommunityCampaign.sol";

/// @title CommunityLoops — creator-chosen, FEE/DEPOSIT-FUNDED dailies for community worlds
/// @notice Owner rulings 2026-09-27 / 2026-09-28: a community world's creator
///         chooses DAILIES at world CREATION (WorldRegistry.DailiesTerms —
///         immutable: fee asset CDT|BYTES, bud fee, owner share and the payout
///         parameters), for ANY community world including Inverted-Ghost ENTRY
///         worlds — each entry's AUTHOR chooses its own terms and gets its own
///         pot and owner-fee accrual (WorldRegistry.registerEntryWorldFull;
///         owner ruling 2026-09-28 — entries no longer share their open
///         world's; an open world has no dailies). Community worlds
///         must NEVER mint BYTES (unlimited free buds would make any faucet a
///         sybil farm — CommunityCampaign header), so the daily reward is paid
///         ONLY out of the world's own pot:
///
///             bud fee (measured receipt) -> ownerFeeBps to the world creator (pull)
///                                        -> the rest into the world's DAILIES POT
///             fund(world, amount)        -> anyone may top up the pot (no cut)
///             daily achiever             <- a bounded slice of the pot
///
///         For an ENROLLED entry of an Inverted-Ghost world, bud fees go to the
///         IG WINNER'S pot while the challenge is live (InvertedGhost.onBud) and
///         switch to the ENTRY's pot once it is won (nothing is charged after
///         the win if the entry has no dailies); deposits always come here
///         (never the winner's pot).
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

    /// Per DAILIES WORLD (registry.dailiesWorld: every world, entries included,
    /// is its own).
    mapping(uint32 => uint256) public pool;                                      // world => pot
    mapping(uint32 => uint256) public ownerOwed;                                 // world => owner share (pull)
    mapping(uint32 => uint256) public ownerEarned;                               // world => lifetime owner share
    mapping(uint32 => mapping(uint32 => bool)) public dayOpened;                 // day => world
    mapping(uint32 => mapping(uint32 => uint256)) public dayBudgetLeft;          // day => world
    mapping(uint32 => mapping(uint32 => mapping(address => bool))) public dailyClaimed; // day => world => wallet

    uint256 private _lock = 1;

    error NotWorldOwner();
    error NoDailies();
    error OpenWorld();
    error NotCampaign();
    error NoBud();
    error BadSlot();
    error NothingToClaim();
    error Reentrant();

    event BudFeePaid(uint32 indexed worldId, address indexed player, uint256 received, uint256 ownerCut);
    event Funded(uint32 indexed worldId, address indexed from, uint256 received);
    event DailyRun(
        address indexed player, uint32 indexed worldId, uint8 slot, uint32 day, uint256 track, bool achieved, uint256 paid
    );
    event OwnerFeeClaimed(uint32 indexed worldId, address indexed owner, uint256 amount);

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
    /// handle (normal worlds; entry worlds outside a live IG pot). Charges the
    /// world's (the ENTRY's) bud fee — no-op when it has no dailies or a zero
    /// fee. The owner share accrues to that world's creator (entry author).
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
    /// untouched) on a rung rotated by the day index, with the world's ModeSpec.
    /// Achieved = finish (racing) / >= 1 tallied event (EVENT_COUNT). The first
    /// achievement per wallet per world per day is paid per the header formula.
    /// The seed is a pure function of (world, day, track) — re-running the same
    /// day reproduces the race; the bud's brain is the differentiator.
    function claimDaily(uint32 worldId, uint8 slot) external nonReentrant returns (bool achieved, uint256 paid) {
        uint32 dw = registry.dailiesWorld(worldId);
        WorldRegistry.DailiesTerms memory d = registry.dailiesOf(dw);
        if (!d.enabled) revert NoDailies();
        if (dw == worldId && worldId != 0) {
            (bool open,) = registry.worldKind(worldId);
            if (open) revert OpenWorld(); // an open world's dailies run in its entries
        }
        if (slot >= 9) revert BadSlot();
        (bool exists,,,, uint256 carId) = campaign.budInfo(msg.sender, worldId, slot);
        if (!exists) revert NoBud();
        uint32 day = today();
        uint256 track;
        (achieved, track) = _runDaily(worldId, carId, day);

        // one paid claim per wallet per DAILIES WORLD per day (each IG entry
        // has its own pot and daily slot)
        if (achieved && !dailyClaimed[day][dw][msg.sender]) {
            dailyClaimed[day][dw][msg.sender] = true;
            paid = _payout(d, dw, day);
            if (paid != 0) _token(d.feeAsset).safeTransfer(msg.sender, paid);
        }
        emit DailyRun(msg.sender, worldId, slot, day, track, achieved, paid);
    }

    /// One eval race on the day's rotated rung (eps 4, the world's ModeSpec).
    function _runDaily(uint32 worldId, uint256 carId, uint32 day) internal returns (bool achieved, uint256 track) {
        (, uint256[] memory rungs,,,,,,) = registry.worldSpec(worldId);
        track = rungs[uint256(day) % rungs.length];
        (, WorldRegistry.ModeSpec memory m) = registry.worldModeSpec(worldId);
        uint256[] memory ids = new uint256[](1);
        ids[0] = carId;
        uint32 seed = uint32(uint256(keccak256(abi.encodePacked("CL.daily", worldId, day, track))));
        // under the world's pinned rules version (v1: the unchanged runRace)
        (, bool fin,) = CampaignLib.race(
            engine, CampaignLib.rulesOf(m), msg.sender, ids, track, CampaignLib.trialCfg(0, engine.brainKind(carId), seed, m)
        );
        achieved = m.winCondition == 2 /* EVENT_COUNT */
            ? CampaignLib.eventTally(engine, msg.sender, m.winEventClass) != 0
            : fin;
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

    function _payout(WorldRegistry.DailiesTerms memory d, uint32 dw, uint32 day) internal returns (uint256 pay) {
        uint256 pot = pool[dw];
        if (!dayOpened[day][dw]) {
            dayOpened[day][dw] = true;
            dayBudgetLeft[day][dw] = pot * d.budgetBps / BPS;
        }
        uint256 left = dayBudgetLeft[day][dw];
        pay = payoutFor(pot, d.claimBps, d.claimCap, left);
        if (pay != 0) {
            dayBudgetLeft[day][dw] = left - pay;
            pool[dw] = pot - pay;
        }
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
