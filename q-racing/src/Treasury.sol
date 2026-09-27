// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// Where the Treasury parks idle USDC (owner ruling 2026-09-27: "untranched" =
/// FULLY SENIOR on every Transmuter tranche asset, protocol-owned). A thin
/// adapter (src/TransmuterSenioritySink.sol) implements this against the live
/// Membrane Transmuter; tests use a mock.
interface ITreasurySink {
    /// Pull `usdc` of USDC from msg.sender (the Treasury approves first) and
    /// deposit it as protocol-owned position.
    function deposit(uint256 usdc) external;
    /// Realize the position's accrued yield and SEND it (USDC) to msg.sender.
    /// Returns the amount sent (the Treasury trusts its own balance delta).
    function claimYield() external returns (uint256);
}

/// @title Treasury — q-racing's USDC fee sink + Monday-daily yield pot
/// @notice Owner rulings 2026-09-27: every q-racing fee (PocketGP hatch 3 USDC,
///         Genesis starter 3 USDC, WorldCampaign/GhostChallenge budding 1 USDC,
///         Breeding 2 USDC — all 6-decimal USDC) lands HERE instead of the CDT
///         RevenueDistributor. The Treasury:
///           1. crank()  — PERMISSIONLESS: moves idle USDC (balance minus what is
///              reserved for pots) into the SINK as protocol-owned liquidity.
///              The sink is SET-ONCE by the owner (the Membrane Transmuter is not
///              live yet); until it is set crank reverts SinkUnset.
///           2. harvestYield() — PERMISSIONLESS: claims the position's yield into
///              the UNASSIGNED pot (reserved: crank never re-deposits it).
///           3. The weekly yield pays the MONDAY DAILY FINISHERS: WorldLoops (the
///              SET-ONCE `recorder`) reports every achieved per-world daily; on a
///              Monday (UTC) the finisher's bud is entered once for that week.
///              After that Monday closes, closeWeek(week) (permissionless, also
///              run lazily by the first claim) assigns the whole UNASSIGNED pot
///              to the week: share = pot / N (round down), the dust stays
///              unassigned and carries to the next week. Each entrant then pulls
///              its share (claim — pull-based, anyone may trigger, paid to the
///              wallet that ran the daily).
///
/// DESIGN CHOICES FLAGGED FOR OWNER REVIEW (documented, minimal v1):
///   - WEEKDAY SOURCE: block.timestamp in UTC. day = ts / 1 days; the Unix epoch
///     (day 0) was a Thursday, so Monday <=> (day + 3) % 7 == 0 and the week
///     index is (day + 3) / 7 (weeks start Monday 00:00 UTC). Validator-skewable
///     by seconds only — irrelevant at day granularity.
///   - ENTRY UNIT = ONE PER BUD (engine carId) PER WEEK, not per wallet: a bud
///     costs a 1-USDC budding fee, which prices sybil entries; per-wallet caps
///     are free to dodge with fresh addresses anyway. A bud reborn into the same
///     slot keeps its carId, so rebirth cannot double-enter. A wallet with k
///     buds that each finish a Monday daily gets k shares.
///   - NOBODY FINISHES: closeWeek with N == 0 assigns nothing — the pot simply
///     carries (stays unassigned) into the next week.
///   - CLOSE ORDER: closeWeek takes ALL currently-unassigned yield, including
///     yield harvested after that Monday; an unclosed week's finishers are
///     incentivized to close promptly (a later week closing first would take
///     the pot). No expiry on unclaimed shares (they stay reserved forever).
contract Treasury {
    IERC20 public immutable usdc;
    address public immutable owner;

    ITreasurySink public sink;   // SET-ONCE (the Transmuter adapter)
    address public recorder;     // SET-ONCE (WorldLoops)

    /// USDC held for the weekly pots (unassigned + assigned-but-unclaimed).
    /// crank() never deposits it.
    uint256 public reserved;
    /// Harvested yield not yet assigned to a week (the carry-forward pot).
    uint256 public unassigned;

    struct Week {
        uint32 entrants;
        bool closed;
        uint256 share;           // per-entrant payout, fixed at close
    }
    mapping(uint32 => Week) public weekInfo;
    /// week => bud carId => payee (0 = not entered)
    mapping(uint32 => mapping(uint256 => address)) public entryOf;
    mapping(uint32 => mapping(uint256 => bool)) public claimed;

    error NotOwner();
    error NotRecorder();
    error AlreadySet();
    error ZeroAddress();
    error SinkUnset();
    error NothingToCrank();
    error WeekOpen();        // the week's Monday has not ended yet
    error NotEntered();
    error AlreadyClaimed();

    event SinkSet(address sink);
    event RecorderSet(address recorder);
    event Cranked(uint256 usdc);
    event YieldHarvested(uint256 usdc);
    event MondayEntry(uint32 indexed week, uint256 indexed carId, address indexed payee);
    event WeekClosed(uint32 indexed week, uint32 entrants, uint256 share, uint256 carried);
    event Claimed(uint32 indexed week, uint256 indexed carId, address indexed payee, uint256 usdc);

    constructor(IERC20 _usdc) {
        usdc = _usdc;
        owner = msg.sender;
    }

    // ------------------------------------------------------------ set-once
    function setSink(ITreasurySink s) external {
        if (msg.sender != owner) revert NotOwner();
        if (address(sink) != address(0)) revert AlreadySet();
        if (address(s) == address(0)) revert ZeroAddress();
        sink = s;
        emit SinkSet(address(s));
    }

    function setRecorder(address r) external {
        if (msg.sender != owner) revert NotOwner();
        if (recorder != address(0)) revert AlreadySet();
        if (r == address(0)) revert ZeroAddress();
        recorder = r;
        emit RecorderSet(r);
    }

    // ------------------------------------------------------------- calendar
    function dayOf(uint256 ts) public pure returns (uint32) {
        return uint32(ts / 1 days);
    }

    /// Monday (UTC) <=> (day + 3) % 7 == 0 (epoch day 0 was a Thursday).
    function isMonday(uint256 ts) public pure returns (bool) {
        return (uint256(dayOf(ts)) + 3) % 7 == 0;
    }

    /// Week index, weeks starting Monday 00:00 UTC.
    function weekOf(uint256 ts) public pure returns (uint32) {
        return uint32((uint256(dayOf(ts)) + 3) / 7);
    }

    /// The timestamp at which week `w`'s Monday ends (Tuesday 00:00 UTC).
    function mondayEnd(uint32 w) public pure returns (uint256) {
        // Monday's day index d satisfies (d + 3) == 7w.
        return (uint256(w) * 7 - 3 + 1) * 1 days;
    }

    // --------------------------------------------------------------- crank
    /// Move idle USDC into the sink. Permissionless.
    function crank() external returns (uint256 amt) {
        ITreasurySink s = sink;
        if (address(s) == address(0)) revert SinkUnset();
        uint256 bal = usdc.balanceOf(address(this));
        amt = bal > reserved ? bal - reserved : 0;
        if (amt == 0) revert NothingToCrank();
        require(usdc.approve(address(s), amt), "approve");
        s.deposit(amt);
        emit Cranked(amt);
    }

    /// Claim the position's yield into the unassigned weekly pot. Permissionless.
    /// Trusts only its own balance delta, never the sink's return value.
    function harvestYield() external returns (uint256 got) {
        ITreasurySink s = sink;
        if (address(s) == address(0)) revert SinkUnset();
        uint256 before = usdc.balanceOf(address(this));
        s.claimYield();
        uint256 afterBal = usdc.balanceOf(address(this));
        got = afterBal > before ? afterBal - before : 0;
        unassigned += got;
        reserved += got;
        emit YieldHarvested(got);
    }

    // ------------------------------------------------------- monday entries
    /// Called by WorldLoops on every ACHIEVED daily. Enters `carId` (paid to
    /// `payee`) into this week's pot iff today is Monday and the bud has not
    /// already entered this week. Silently a no-op otherwise (the daily must
    /// never revert because of the pot).
    function recordDailyFinisher(uint256 carId, address payee) external returns (bool entered) {
        if (msg.sender != recorder) revert NotRecorder();
        if (!isMonday(block.timestamp)) return false;
        uint32 w = weekOf(block.timestamp);
        if (entryOf[w][carId] != address(0)) return false;
        entryOf[w][carId] = payee;
        weekInfo[w].entrants++;
        emit MondayEntry(w, carId, payee);
        return true;
    }

    // --------------------------------------------------------- close/claim
    /// Assign the unassigned pot to week `w` once its Monday has ended.
    /// Permissionless; idempotent via the closed flag (run lazily by claim).
    function closeWeek(uint32 w) public {
        Week storage wk = weekInfo[w];
        if (wk.closed) return;
        if (block.timestamp < mondayEnd(w)) revert WeekOpen();
        wk.closed = true;
        uint32 n = wk.entrants;
        if (n == 0) {
            emit WeekClosed(w, 0, 0, unassigned); // nobody finished: pot carries
            return;
        }
        uint256 share = unassigned / n;
        wk.share = share;
        unassigned -= share * n; // dust stays unassigned -> next week
        emit WeekClosed(w, n, share, unassigned);
    }

    /// Pull one entrant's share of week `w`. Anyone may trigger; the USDC goes
    /// to the recorded payee. Double-claim blocked per (week, carId).
    function claim(uint32 w, uint256 carId) external returns (uint256 amt) {
        address payee = entryOf[w][carId];
        if (payee == address(0)) revert NotEntered();
        if (claimed[w][carId]) revert AlreadyClaimed();
        closeWeek(w);
        claimed[w][carId] = true;
        amt = weekInfo[w].share;
        reserved -= amt;
        if (amt > 0) require(usdc.transfer(payee, amt), "usdc");
        emit Claimed(w, carId, payee, amt);
    }
}
