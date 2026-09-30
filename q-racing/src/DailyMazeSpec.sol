// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TileTable} from "./TileTable.sol";

/// A world's DAILY-MAZE spec (world dailies v2, 2026-09-28; research/DEV-NOTES.md
/// "World + community dailies v2"). The PocketGP shared daily (DailyMaze +
/// MazeGen + Learnability) generalized: every day a fresh maze is generated
/// on-chain from (world, day) in the WORLD'S OWN STYLE — its size, junction
/// density and its own tile classes placed where they mean something:
///
///   crates   (0xF0, Shooting)  on straight runs of the driving line
///   hurdles  (0xE0, Jumping)   across 1-wide straight corridors of the line
///   items    (0x90, Delivery)  on the line, each followed by a deposit
///   deposits (0xA0, Delivery)  on the line AFTER an item (carry state gates it)
///   plots    (0xD0, Farm)      beside the line (drive in, tend, harvest)
///   boosts   (speed 3, Venturi) at the head of straight runs of the line
///   goo      (sticky)          anywhere, or only BESIDE the line (Venturi)
///   reserved (0x50..0xC0 minus 0x90/0xA0) beside the line (inert road)
///
/// w == 0 means "no daily maze" (the legacy rung-rotation daily). Every bound
/// below is enforced by DailyMazeLib.validate, the ONE gate both registration
/// surfaces use (WorldLoops.registerDailyMaze for campaign worlds,
/// WorldRegistry._setDailies for community worlds).
struct DailyMazeSpec {
    uint8 w;           // 0 = disabled; else 7..MAX_DIM (even rounds down, like MazeGen)
    uint8 h;
    uint8 openPct;     // junction density: share of interior walls knocked out (MazeGen 40)
    uint8 goo;         // sticky tiles
    bool gooOffLine;   // Venturi: goo only BESIDE the driving line, never on it
    uint8 boosts;      // boost pads (speed 3) at the head of straight runs of the line
    uint8 crates;      // 0xF0 on the line (Shooting)
    uint8 hurdles;     // 0xE0 across corridors of the line (Jumping)
    uint8 items;       // 0x90 on the line (Delivery; needs carryEnabled)
    uint8 deposits;    // 0xA0 on the line after an item (Delivery; needs carryEnabled)
    uint8 plots;       // 0xD0 beside the line (Farm)
    uint8 reservedClass; // one reserved inert class byte (0 = none)
    uint8 reservedCount;
    uint16 maxTicks;   // the daily race's tick budget (0 = engine default 100)
}
// FAMILY DRAW (2026-09-30, research/dailies-difficulty.md §5). A spec with
// w == FAMILY_W (1 — below MIN_DIM, so never a maze) is a FAMILY DRAW: h is the
// family id (WorldFamilyGen: 1 LADDER, 2 VENTURI, 3 HURDLE, 4 CRATE,
// 5 DELIVERY, 6 FARM) — a fresh draw of the world's OWN track family per
// (world, day) — every other shape field is 0 and only maxTicks applies.
// Encoded in-band (not a new struct field) so the struct ABI — every
// registration selector, the stored specs, the UI tuples — is unchanged; the
// "daily is on" test every consumer uses (w != 0) holds as-is.
// DailyMazeLib.familyOf reads it.

// Daily GHOST kinds (community DailiesTerms.ghostKind). SCRIPTED is not a
// daily kind: see DailyMazeLib header.
uint8 constant DG_NONE = 0;  // solo daily, base tier only
uint8 constant DG_WORLD = 1; // an IG ENTRY's open world's posted BRAIN ghost (entry worlds only)
uint8 constant DG_BRAIN = 2; // a frozen snapshot of the creator's bud (CommunityLoops.snapshotDailyGhost)

/// @title DailyMazeLib — the ONE daily-maze spec validation gate
/// @notice Pure; returns false (the caller reverts with its own error) on any
///         out-of-bounds or unplayable-by-construction spec.
///
///         WHY NO SCRIPTED DAILY GHOST. A script is a fixed per-tick move list,
///         so it is track-specific and the daily track changes every day. The
///         only way to have one would be to derive a script from each day's
///         maze at roll time (BFS path -> moves). Measured (research/
///         inverted-ghost.md §10): a time-optimal script is UNBEATABLE without
///         contact (S0: 2 wins in 1,600 races) and a start-cell DUEL COIN with
///         contact (a lost duel desyncs the script: ~54% for every finishing
///         arm, memorizer == intended). The dailies race WITH contact, so a
///         generated script would pay the ghost tier on duel luck, not skill.
///         A deliberately slowed script is just a time bar, which the base tier
///         already is. So SCRIPTED is rejected for dailies; an IG world whose
///         ghost is SCRIPTED (or TIME_BAR) runs its daily solo (DG_WORLD finds
///         no BRAIN ghost -> base tier only).
library DailyMazeLib {
    uint8 internal constant MIN_DIM = 7;
    /// 13 (with openness >= 25) keeps a WORST-CASE roll — all 6 attempts,
    /// each generate + class BFS + the aliasing scan, then addTrack — under the
    /// 15M gas target; a 15x15 worst case measured 21.3M (test/WorldDaily.t.sol
    /// test_style_max_bounds_gas). Openness below 25 fails the aliasing bar
    /// on most seeds (MazeGen: 20% -> 37% pass), i.e. burns all 6 attempts.
    uint8 internal constant MAX_DIM = 13;
    uint8 internal constant MIN_OPEN_PCT = 25;
    uint8 internal constant MAX_OPEN_PCT = 60;
    uint8 internal constant MAX_GOO = 6;
    uint8 internal constant MAX_BOOSTS = 4;
    uint8 internal constant MAX_HURDLES = 3;
    /// crates + hurdles + items + deposits: every on-line tile needs 3 cells of
    /// line to itself (spacing), and an 11x11 line is ~14-24 cells.
    uint8 internal constant MAX_ON_LINE = 6;
    uint8 internal constant MAX_PLOTS = 8;
    uint8 internal constant MAX_RESERVED = 6;
    uint16 internal constant MAX_TICKS = 100; // == QRaceBase.MAX_RACE_TICKS_BOUND
    /// FAMILY DRAW: a family spec's `w` marker, and the last family id
    /// (WorldFamilyGen.FAM_MAX; mirrored, no import cycle).
    uint8 internal constant FAMILY_W = 1;
    uint8 internal constant FAM_MAX = 6;

    // ModeSpec value mirrors (WorldRegistry's file-level MS_* constants; kept
    // local so this file imports nothing but TileTable — no import cycle).
    uint8 internal constant WIN_EVENT_COUNT = 2;
    uint8 internal constant EV_SMASH = 0;
    uint8 internal constant EV_HARVEST = 2;
    uint8 internal constant EV_DELIVER = 3;

    function enabled(DailyMazeSpec memory s) internal pure returns (bool) {
        return s.w != 0;
    }

    /// `declared` = the world's ModeSpec.tileClasses; `requireDeclared` makes
    /// every placed class a declared one (community worlds: the world's OWN
    /// classes). Campaign worlds pass false (W3/W4 predate declared classes —
    /// crates and hurdles are always-live engine rows).
    function validate(
        DailyMazeSpec memory s,
        uint8 winCondition,
        uint8 winEventClass,
        bool carryEnabled,
        bytes memory declared,
        bool requireDeclared
    ) internal pure returns (bool) {
        if (s.w == 0) {
            // disabled: the whole spec must be zero (no half-configured maze)
            return s.h == 0 && s.openPct == 0 && s.goo == 0 && !s.gooOffLine && s.boosts == 0 && s.crates == 0
                && s.hurdles == 0 && s.items == 0 && s.deposits == 0 && s.plots == 0 && s.reservedClass == 0
                && s.reservedCount == 0 && s.maxTicks == 0;
        }
        if (s.w == FAMILY_W) return _validFamily(s, winCondition, winEventClass, carryEnabled, declared, requireDeclared);
        if (s.w < MIN_DIM || s.h < MIN_DIM || s.w > MAX_DIM || s.h > MAX_DIM) return false;
        if (s.openPct < MIN_OPEN_PCT || s.openPct > MAX_OPEN_PCT || s.goo > MAX_GOO || s.boosts > MAX_BOOSTS) return false;
        if (s.hurdles > MAX_HURDLES || s.plots > MAX_PLOTS || s.reservedCount > MAX_RESERVED) return false;
        if (uint256(s.crates) + s.hurdles + s.items + s.deposits > MAX_ON_LINE) return false;
        if (s.maxTicks > MAX_TICKS) return false;

        // DELIVERY: items and deposits come as a set, and only with carry armed
        // (a carry tile on a non-carry race is inert road — pointless content).
        if ((s.items == 0) != (s.deposits == 0)) return false;
        if (s.items != 0 && !carryEnabled) return false;

        // RESERVED: one inert class, never a carry tile (those have the
        // delivery rules above) and never a live class byte.
        if ((s.reservedClass == 0) != (s.reservedCount == 0)) return false;
        if (s.reservedClass != 0) {
            uint8 r = s.reservedClass;
            if (!TileTable.reservedClass(r) || TileTable.isPickupItem(r) || TileTable.isDeposit(r)) return false;
        }

        // EVENT_COUNT worlds must be able to score today: the tallied class's
        // tiles have to be on the maze.
        if (winCondition == WIN_EVENT_COUNT) {
            if (winEventClass == EV_DELIVER && s.items == 0) return false;
            if (winEventClass == EV_HARVEST && s.plots == 0) return false;
            if (winEventClass == EV_SMASH && s.crates == 0) return false;
        }

        if (requireDeclared) {
            if (s.crates != 0 && !_has(declared, TileTable.CRATE)) return false;
            if (s.hurdles != 0 && !_has(declared, TileTable.HURDLE)) return false;
            if (s.items != 0 && !(_has(declared, TileTable.PICKUP_ITEM) && _has(declared, TileTable.BELT))) {
                return false;
            }
            if (s.plots != 0 && !_has(declared, TileTable.PLOT)) return false;
            if (s.reservedClass != 0 && !_has(declared, s.reservedClass)) return false;
        }
        return true;
    }

    /// The family id of a FAMILY-DRAW spec (0 = the generated maze / disabled).
    function familyOf(DailyMazeSpec memory s) internal pure returns (uint8) {
        return s.w == FAMILY_W ? s.h : 0;
    }

    /// A FAMILY-DRAW spec: w == FAMILY_W, h = a known family, every other shape
    /// field zero, and the family's classes must fit the world (the same rules
    /// as the maze fields: carry tiles only with carry armed, an EVENT_COUNT
    /// world's tallied class must be on today's track, declared classes).
    function _validFamily(
        DailyMazeSpec memory s,
        uint8 winCondition,
        uint8 winEventClass,
        bool carryEnabled,
        bytes memory declared,
        bool requireDeclared
    ) private pure returns (bool) {
        uint8 f = s.h;
        if (f == 0 || f > FAM_MAX || s.maxTicks > MAX_TICKS) return false;
        if (s.openPct != 0 || s.goo != 0 || s.gooOffLine || s.boosts != 0 || s.crates != 0) return false;
        if (s.hurdles != 0 || s.items != 0 || s.deposits != 0 || s.plots != 0 || s.reservedClass != 0) return false;
        if (s.reservedCount != 0) return false;
        if (f == 5 && !carryEnabled) return false; // DELIVERY places items + deposits
        if (winCondition == WIN_EVENT_COUNT) {
            if (winEventClass == EV_DELIVER && f != 5) return false;
            if (winEventClass == EV_HARVEST && f != 6) return false;
            if (winEventClass == EV_SMASH && f != 4) return false;
        }
        if (requireDeclared) {
            if (f == 3 && !_has(declared, TileTable.HURDLE)) return false;
            if (f == 4 && !_has(declared, TileTable.CRATE)) return false;
            if (f == 5 && !(_has(declared, TileTable.PICKUP_ITEM) && _has(declared, TileTable.BELT))) return false;
            if (f == 6 && !_has(declared, TileTable.PLOT)) return false;
        }
        return true;
    }

    function _has(bytes memory set, uint8 b) private pure returns (bool) {
        for (uint256 i; i < set.length; i++) {
            if (uint8(set[i]) == b) return true;
        }
        return false;
    }
}
