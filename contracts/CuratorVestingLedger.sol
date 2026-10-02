// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {MembraneMath} from "./lib/Math.sol";
import {Tokenfactory} from "./lib/Tokenfactory.sol";

/// @title  ICuratorVestingLedger
/// @notice Write surface of the curator vested-tranche ledger.
interface ICuratorVestingLedger {
    /// @notice Open a new tranche of `amount` MBRN for `curator`, vesting
    ///         linearly over `VEST_DURATION_S` from now. PointsSystem only.
    function addTranche(address curator, uint256 amount) external;

    /// @notice Slash mirror: burn `min(slashFracWad · U, slashAmount)` of the
    ///         curator's UNVESTED balance `U`. Wired slashers only.
    function applySlashMirror(address curator, uint256 slashFracWad, uint256 slashAmount)
        external
        returns (uint256 burned);
}

/// @title  CuratorVestingLedger
/// @notice PORT-ONLY (no Rust analogue). Holds the curator vested-tenure
///         layer as per-accrual tranches, each on its own linear timer
///         (docs/CURATOR-POINTS-ACQUISITION-PLAN.md §3 C4/C5; source design
///         "Curator Points & Lender Acquisition Model", 2026-09-30).
///
///         Unvested points are NOT tokens
///         ------------------------------
///         A tranche is a mint ceiling, not a balance: MBRN is minted only
///         as it vests, on `release`. Unvested points therefore cannot be
///         deposited into Disco (so they can never be slashed INTO a market)
///         and the slash mirror is a cancel-mint — nothing is sold, nothing
///         moves, which is the design's "burned, never sold" property by
///         construction.
///
///         No departure gating
///         -------------------
///         There is no forfeiture path other than the slash mirror. A curator
///         who stops curating keeps every tranche; each keeps vesting on its
///         own timer. Leaving costs only the FUTURE tranches (and tenure,
///         tracked by PointsSystem) — the design's retention lever.
///
///         Slash mirror
///         ------------
///         `M = min(s · U, S)` where `s` = fraction of the curator's Disco
///         deposit slashed (WAD), `S` = MBRN amount slashed, `U` = unvested
///         balance at slash time. Since `M <= s·U <= U` the burn can never
///         exceed what is unvested (design open decision 5 is moot under
///         this formula). Both slash assets — the Disco deposit and the
///         vested rewards — are MBRN (owner ruling 2026-10-02), so `S` and
///         `U` are commensurable with no price read.
///
///         Each tranche is re-based at the slash: its vested-but-unreleased
///         part moves to the curator's `settled` balance, its unvested
///         remainder is cut pro-rata and restarts at `now` with the SAME
///         `end`, so the surviving balance keeps its original unlock date.
///
///         No owner, no tunables: constants + a deployer-gated one-shot
///         `initialize`, matching PointsSystem.
contract CuratorVestingLedger is ReentrancyGuard, ICuratorVestingLedger {
    // -----------------------------------------------------------------
    // Constants
    // -----------------------------------------------------------------

    /// @notice Per-tranche linear vesting duration (design: 4-year linear;
    ///         open decision 1 "linear vs cliff" defaults to linear).
    uint256 public constant VEST_DURATION_S = 4 * 365 days;

    /// @notice Live-tranche cap per curator. PointsSystem opens at most one
    ///         tranche per (curator, closed epoch); at 30-day epochs a 4-year
    ///         window holds ~49, and fully released tranches are pruned on
    ///         `release`. The cap bounds every per-curator loop.
    uint256 public constant MAX_LIVE_TRANCHES = 64;

    uint256 internal constant WAD = 1e18;

    // -----------------------------------------------------------------
    // Immutables + one-shot wiring
    // -----------------------------------------------------------------

    /// @notice MBRN. This contract must hold MINTER_ROLE.
    IERC20 public immutable mbrn;

    /// @notice Deployer, used only to gate `initialize`.
    address public immutable deployer;

    /// @notice Sole caller of `addTranche`.
    address public pointsSystem;

    /// @notice Callers of `applySlashMirror` (the Disco slash path).
    mapping(address => bool) public isSlasher;

    // -----------------------------------------------------------------
    // State
    // -----------------------------------------------------------------

    /// @notice One accrual. Linear from `start` to `end`; `released` is the
    ///         part of `amount` already moved out (minted or settled).
    struct Tranche {
        uint64 start;
        uint64 end;
        uint128 amount;
        uint128 released;
    }

    mapping(address curator => Tranche[]) internal _tranches;

    /// @notice Vested MBRN materialized out of re-based tranches by a slash,
    ///         not yet minted. Paid on the next `release`.
    mapping(address curator => uint256) public settled;

    /// @notice Global conservation ledger:
    ///         totalAdded == totalMinted + totalBurned + outstanding
    ///         where outstanding = Σ(amount − released) + Σ settled.
    uint256 public totalAdded;
    uint256 public totalMinted;
    uint256 public totalBurned;

    // -----------------------------------------------------------------
    // Events / errors
    // -----------------------------------------------------------------

    event Initialized(address pointsSystem, address[] slashers);
    event TrancheAdded(address indexed curator, uint256 amount, uint64 start, uint64 end);
    event Released(address indexed curator, uint256 amount);
    event SlashMirrored(
        address indexed curator,
        uint256 slashFracWad,
        uint256 slashAmount,
        uint256 unvestedBefore,
        uint256 burned
    );

    error NotDeployer(address caller);
    error NotPointsSystem(address caller);
    error NotSlasher(address caller);
    error AlreadyInitialized();
    error ZeroAddress();
    error TooManyTranches(address curator);
    error AmountTooLarge(uint256 amount);
    error SlashFractionTooHigh(uint256 slashFracWad);
    error NothingToRelease();

    // -----------------------------------------------------------------
    // Constructor + wiring
    // -----------------------------------------------------------------

    constructor(IERC20 mbrn_) {
        if (address(mbrn_) == address(0)) revert ZeroAddress();
        mbrn = mbrn_;
        deployer = msg.sender;
    }

    /// @notice One-shot launch wiring. Deployer-only, callable once.
    function initialize(address pointsSystem_, address[] calldata slashers) external {
        if (msg.sender != deployer) revert NotDeployer(msg.sender);
        if (pointsSystem != address(0)) revert AlreadyInitialized();
        if (pointsSystem_ == address(0)) revert ZeroAddress();
        pointsSystem = pointsSystem_;
        for (uint256 i; i < slashers.length; ++i) {
            if (slashers[i] == address(0)) revert ZeroAddress();
            isSlasher[slashers[i]] = true;
        }
        emit Initialized(pointsSystem_, slashers);
    }

    // -----------------------------------------------------------------
    // Accrue
    // -----------------------------------------------------------------

    /// @inheritdoc ICuratorVestingLedger
    /// @dev Auth (N12): only PointsSystem — tranche creation was internal
    ///      to its vested-bucket claim before the split.
    function addTranche(address curator, uint256 amount) external {
        if (msg.sender != pointsSystem) revert NotPointsSystem(msg.sender);
        if (curator == address(0)) revert ZeroAddress();
        if (amount == 0) return;
        if (amount > type(uint128).max) revert AmountTooLarge(amount);

        Tranche[] storage ts = _tranches[curator];
        if (ts.length >= MAX_LIVE_TRANCHES) _prune(ts);
        if (ts.length >= MAX_LIVE_TRANCHES) revert TooManyTranches(curator);

        uint64 start = uint64(block.timestamp);
        uint64 end = uint64(block.timestamp + VEST_DURATION_S);
        ts.push(Tranche({start: start, end: end, amount: uint128(amount), released: 0}));
        totalAdded += amount;
        emit TrancheAdded(curator, amount, start, end);
    }

    // -----------------------------------------------------------------
    // Release
    // -----------------------------------------------------------------

    /// @notice Mint everything the caller has vested so far.
    function release() external nonReentrant returns (uint256 amount) {
        address curator = msg.sender;
        Tranche[] storage ts = _tranches[curator];
        amount = settled[curator];
        settled[curator] = 0;
        for (uint256 i; i < ts.length; ++i) {
            Tranche storage t = ts[i];
            uint256 v = _vested(t);
            uint256 due = v - t.released;
            if (due != 0) {
                t.released = uint128(v);
                amount += due;
            }
        }
        _prune(ts);
        if (amount == 0) revert NothingToRelease();
        totalMinted += amount;
        Tokenfactory.mint(mbrn, curator, amount);
        emit Released(curator, amount);
    }

    // -----------------------------------------------------------------
    // Slash mirror
    // -----------------------------------------------------------------

    /// @inheritdoc ICuratorVestingLedger
    /// @dev Attacker direction: the slashed curator wants `burned` LOW. Each
    ///      tranche's cut floors, so `M − n < burned <= M` for n live
    ///      tranches (n <= MAX_LIVE_TRANCHES wei of under-burn, sub-economic);
    ///      `burned` can never exceed `M` or any tranche's unvested part.
    function applySlashMirror(address curator, uint256 slashFracWad, uint256 slashAmount)
        external
        returns (uint256 burned)
    {
        if (!isSlasher[msg.sender]) revert NotSlasher(msg.sender);
        if (slashFracWad > WAD) revert SlashFractionTooHigh(slashFracWad);

        Tranche[] storage ts = _tranches[curator];
        uint256 u = _unvested(ts);
        uint256 m = MembraneMath.mulRatio(u, slashFracWad, WAD);
        if (slashAmount < m) m = slashAmount;

        if (m != 0) {
            uint64 nowTs = uint64(block.timestamp);
            uint256 toSettle;
            for (uint256 i; i < ts.length; ++i) {
                Tranche storage t = ts[i];
                uint256 v = _vested(t);
                toSettle += v - t.released;
                uint256 remaining = uint256(t.amount) - v;
                uint256 cut = MembraneMath.mulRatio(remaining, m, u);
                burned += cut;
                // Re-base: keep `end`, restart the schedule at now over what
                // survives. remaining == 0 iff end <= now (fully vested).
                t.start = nowTs < t.end ? nowTs : t.end;
                t.amount = uint128(remaining - cut);
                t.released = 0;
            }
            settled[curator] += toSettle;
            totalBurned += burned;
            _prune(ts);
        }
        emit SlashMirrored(curator, slashFracWad, slashAmount, u, burned);
    }

    // -----------------------------------------------------------------
    // Views
    // -----------------------------------------------------------------

    /// @notice MBRN `curator` could mint right now via `release`.
    function releasable(address curator) external view returns (uint256 amount) {
        Tranche[] storage ts = _tranches[curator];
        amount = settled[curator];
        for (uint256 i; i < ts.length; ++i) {
            amount += _vested(ts[i]) - ts[i].released;
        }
    }

    /// @notice `U` — the curator's unvested balance (what the slash mirror
    ///         bites and what the curator walks away from FUTURE accrual of).
    function unvested(address curator) external view returns (uint256) {
        return _unvested(_tranches[curator]);
    }

    function trancheCount(address curator) external view returns (uint256) {
        return _tranches[curator].length;
    }

    function tranche(address curator, uint256 i) external view returns (Tranche memory) {
        return _tranches[curator][i];
    }

    // -----------------------------------------------------------------
    // Internals
    // -----------------------------------------------------------------

    function _vested(Tranche storage t) private view returns (uint256) {
        uint256 end = t.end;
        if (block.timestamp >= end) return t.amount;
        uint256 start = t.start;
        if (block.timestamp <= start) return 0;
        return MembraneMath.mulRatio(t.amount, block.timestamp - start, end - start);
    }

    function _unvested(Tranche[] storage ts) private view returns (uint256 u) {
        for (uint256 i; i < ts.length; ++i) {
            u += uint256(ts[i].amount) - _vested(ts[i]);
        }
    }

    /// @dev Swap-pop every tranche with nothing left to pay out.
    function _prune(Tranche[] storage ts) private {
        uint256 i;
        while (i < ts.length) {
            Tranche storage t = ts[i];
            if (t.released == t.amount) {
                ts[i] = ts[ts.length - 1];
                ts.pop();
            } else {
                ++i;
            }
        }
    }
}
