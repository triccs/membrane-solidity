// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {QRaceEngine} from "./QRaceEngine.sol";
import {WorldRegistry} from "./WorldRegistry.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {CampaignLib} from "./CampaignLib.sol";
import {IWorldRegistryRead, ICampaignBuds} from "./CommunityCampaign.sol";

/// @title CommunityLoops — owner-toggled, FEE-FUNDED dailies for community worlds
/// @notice Owner ruling 2026-09-27: a community world's owner may switch on
///         DAILIES for their world, together with an owner-set BUD FEE (CDT or
///         BYTES). Community worlds must NEVER mint BYTES (unlimited free buds
///         would make any faucet a sybil farm — CommunityCampaign header), so the
///         daily reward is paid ONLY out of the world's own fee pool:
///
///             bud fee (measured receipt) -> ownerFeeBps to the world owner (pull)
///                                        -> the rest into the world's DAILY POOL
///             daily achiever             <- a bounded slice of the pool (pull)
///
///         This is WorldLoops' daily (src/WorldLoops.sol claimDaily — one eval
///         race on a rung rotated by the day index, achieved = finish / >=1 event,
///         once per wallet per world per day) re-pointed at CommunityCampaign buds
///         and a self-funded pool. WorldLoops itself is NOT touched.
///
/// PAYOUT FORMULA (bounded, first-come; FLAGGED FOR OWNER REVIEW):
///   - the day's BUDGET is fixed at the day's first achieving claim:
///       budget = pool * DAILY_BUDGET_BPS / BPS          (10% of the pool / day)
///   - each achieving wallet (one per world per day) is paid
///       pay = min(pool * CLAIM_BPS / BPS, budFee, budgetRemaining)
///     (1% of the current pool, never more than ONE bud fee, never past the
///     day's budget). The pool therefore decays geometrically and never
///     empties in a day; the budFee cap means a sybil wallet (which had to pay
///     a bud fee to own a bud here) earns back at most one bud fee per day.
///   - achieved-but-unpaid (budget spent) still consumes the wallet's day.
///
/// ANTI-RUG: the fee asset, bud fee and owner fee are IMMUTABLE once configured
/// (configureDailies is one-shot). The owner may later toggle `on` off/on — that
/// only stops/restarts FEE COLLECTION; claims keep paying from whatever pool
/// exists, so switching off can never strand budders' money, and the owner has
/// no withdrawal path for the pool.
contract CommunityLoops {
    using SafeERC20 for IERC20;

    uint256 public constant BPS = 10_000;
    uint256 public constant DAILY_BUDGET_BPS = 1_000; // 10% of the pool per world per day
    uint256 public constant CLAIM_BPS = 100;          // 1% of the pool per achiever
    uint8 public constant EVAL_EPS = 4;               // production nerves (WorldLoops.EVAL_EPS)
    uint8 public constant FEE_CDT = 0;
    uint8 public constant FEE_BYTES = 1;

    QRaceEngine public immutable engine;
    IWorldRegistryRead public immutable registry;
    ICampaignBuds public immutable campaign; // CommunityCampaign (the only onBud caller)
    IERC20 public immutable cdt;
    IERC20 public immutable bytesToken;

    struct Daily {
        bool configured;
        bool on;           // fee collection active
        address owner;     // the world's registry creator at configuration
        IERC20 token;      // CDT or BYTES
        uint256 budFee;    // per bud (nominal)
        uint16 ownerFeeBps;
        uint256 pool;      // daily reward pool (measured receipts net of owner fee)
        uint256 ownerEarned;
    }

    mapping(uint32 => Daily) internal dailies;
    mapping(uint32 => uint256) public ownerOwed;                                 // world => owner fee (pull)
    mapping(uint32 => mapping(uint32 => bool)) public dayOpened;                 // day => world
    mapping(uint32 => mapping(uint32 => uint256)) public dayBudgetLeft;          // day => world
    mapping(uint32 => mapping(uint32 => mapping(address => bool))) public dailyClaimed; // day => world => wallet

    uint256 private _lock = 1;

    error NotWorldOwner();
    error NotNormalWorld();
    error AlreadyConfigured();
    error NotConfigured();
    error BadFeeAsset(uint8 asset);
    error OwnerFeeTooHigh(uint256 bps);
    error NotCampaign();
    error NoBud();
    error BadSlot();
    error NothingToClaim();
    error Reentrant();

    event DailiesConfigured(uint32 indexed worldId, address indexed owner, address token, uint256 budFee, uint16 ownerFeeBps);
    event DailiesToggled(uint32 indexed worldId, bool on);
    event BudFeePaid(uint32 indexed worldId, address indexed player, uint256 received, uint256 ownerCut);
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

    // --------------------------------------------------------------- owner
    /// ONE-SHOT: switch on fee-funded dailies for YOUR normal community world
    /// (open/entry worlds use the Inverted-Ghost fee instead). Terms immutable.
    function configureDailies(uint32 worldId, uint8 feeAsset, uint256 budFee, uint16 ownerFeeBps) external {
        (address creator,,,,,,,) = registry.worldSpec(worldId);
        if (creator != msg.sender) revert NotWorldOwner();
        (bool open, uint32 parent) = registry.worldKind(worldId);
        if (open || parent != 0) revert NotNormalWorld();
        Daily storage d = dailies[worldId];
        if (d.configured) revert AlreadyConfigured();
        if (ownerFeeBps > BPS) revert OwnerFeeTooHigh(ownerFeeBps);
        IERC20 t;
        if (feeAsset == FEE_CDT) t = cdt;
        else if (feeAsset == FEE_BYTES) t = bytesToken;
        else revert BadFeeAsset(feeAsset);
        d.configured = true;
        d.on = true;
        d.owner = msg.sender;
        d.token = t;
        d.budFee = budFee;
        d.ownerFeeBps = ownerFeeBps;
        emit DailiesConfigured(worldId, msg.sender, address(t), budFee, ownerFeeBps);
    }

    /// Toggle FEE COLLECTION (the dailies' funding). Claims keep paying from the
    /// existing pool either way — toggling off can never strand budders' fees.
    function setDailiesOn(uint32 worldId, bool on) external {
        Daily storage d = dailies[worldId];
        if (!d.configured) revert NotConfigured();
        if (d.owner != msg.sender) revert NotWorldOwner();
        d.on = on;
        emit DailiesToggled(worldId, on);
    }

    // ---------------------------------------------------------------- fees
    /// Called by CommunityCampaign on every bud into a NORMAL world. No-op
    /// unless the world's dailies are configured, on, and the fee is nonzero.
    function onBud(uint32 worldId, address player) external nonReentrant {
        if (msg.sender != address(campaign)) revert NotCampaign();
        Daily storage d = dailies[worldId];
        if (!d.on || d.budFee == 0) return;
        IERC20 t = d.token;
        uint256 b0 = t.balanceOf(address(this));
        t.safeTransferFrom(player, address(this), d.budFee);
        uint256 received = t.balanceOf(address(this)) - b0; // measured (defense in depth)
        uint256 ownerCut = received * d.ownerFeeBps / BPS;
        ownerOwed[worldId] += ownerCut;
        d.ownerEarned += ownerCut;
        d.pool += received - ownerCut;
        emit BudFeePaid(worldId, player, received, ownerCut);
    }

    function claimOwnerFee(uint32 worldId) external nonReentrant returns (uint256 amount) {
        Daily storage d = dailies[worldId];
        if (d.owner != msg.sender) revert NotWorldOwner();
        amount = ownerOwed[worldId];
        if (amount == 0) revert NothingToClaim();
        ownerOwed[worldId] = 0;
        d.token.safeTransfer(msg.sender, amount);
        emit OwnerFeeClaimed(worldId, msg.sender, amount);
    }

    // --------------------------------------------------------------- daily
    /// The world's DAILY: YOUR bud at `slot` runs ONE eval race (weights
    /// untouched) on a rung rotated by the day index, with the world's ModeSpec.
    /// Achieved = finish (racing) / >= 1 tallied event (EVENT_COUNT). The first
    /// achievement per wallet per world per day is paid per the header formula.
    /// The seed is a pure function of (world, day, track) — re-running the same
    /// day reproduces the race; the bud's brain is the differentiator.
    function claimDaily(uint32 worldId, uint8 slot) external nonReentrant returns (bool achieved, uint256 paid) {
        Daily storage d = dailies[worldId];
        if (!d.configured) revert NotConfigured();
        if (slot >= 9) revert BadSlot();
        (bool exists,,,, uint256 carId) = campaign.budInfo(msg.sender, worldId, slot);
        if (!exists) revert NoBud();
        uint32 day = today();
        uint256 track;
        (achieved, track) = _runDaily(worldId, carId, day);

        if (achieved && !dailyClaimed[day][worldId][msg.sender]) {
            dailyClaimed[day][worldId][msg.sender] = true;
            paid = _payout(d, worldId, day);
            if (paid != 0) d.token.safeTransfer(msg.sender, paid);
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
        (, bool fin,) =
            engine.runRace(msg.sender, ids, track, CampaignLib.trialCfg(0, engine.brainKind(carId), seed, m));
        achieved = m.winCondition == 2 /* EVENT_COUNT */
            ? CampaignLib.eventTally(engine, msg.sender, m.winEventClass) != 0
            : fin;
    }

    /// The per-claim payout formula (pure, for UIs and tests): 1% of the current
    /// pool, capped at one bud fee and at the day's remaining budget.
    function payoutFor(uint256 pool, uint256 budFee, uint256 budgetLeft) public pure returns (uint256 pay) {
        pay = pool * CLAIM_BPS / BPS;
        if (pay > budFee) pay = budFee;
        if (pay > budgetLeft) pay = budgetLeft;
    }

    function _payout(Daily storage d, uint32 worldId, uint32 day) internal returns (uint256 pay) {
        uint256 pool = d.pool;
        if (!dayOpened[day][worldId]) {
            dayOpened[day][worldId] = true;
            dayBudgetLeft[day][worldId] = pool * DAILY_BUDGET_BPS / BPS;
        }
        uint256 left = dayBudgetLeft[day][worldId];
        pay = payoutFor(pool, d.budFee, left);
        if (pay != 0) {
            dayBudgetLeft[day][worldId] = left - pay;
            d.pool = pool - pay;
        }
    }

    // ---------------------------------------------------------------- views
    function dailyInfo(uint32 worldId)
        external
        view
        returns (
            bool configured,
            bool on,
            address owner,
            address token,
            uint256 budFee,
            uint16 ownerFeeBps,
            uint256 pool,
            uint256 ownerEarned
        )
    {
        Daily storage d = dailies[worldId];
        return (d.configured, d.on, d.owner, address(d.token), d.budFee, d.ownerFeeBps, d.pool, d.ownerEarned);
    }
}
