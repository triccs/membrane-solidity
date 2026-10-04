// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {DailyMazeSpec} from "../src/DailyMazeSpec.sol";
import {WorldLoops} from "../src/WorldLoops.sol";

/// @title DailySpecs — the campaign worlds' DAILY-MAZE specs (dailies v2)
/// @notice One spec per campaign world, registered post-deploy with
///         WorldLoops.registerDailyMaze(worldId, spec) (campaign-launch-
///         runbook.md step 4). Each is the world's STYLE as data: the base is
///         the PocketGP daily shape (11x11, MazeGen openness 40, 3 goo, 2 boost
///         pads) and each world swaps in its own content. Every preset is
///         rolled over 30 days in test/WorldDaily.t.sol (valid-roll rate,
///         aliasing, gas) — the numbers are in research/DEV-NOTES.md
///         "World + community dailies v2".
///         DIFFICULTY MEASURED 2026-09-29 (research/dailies-difficulty.md):
///         with certified NN buds these mazes are unwinnable on every world
///         (certified solo 0-14%) and no preset inside the DailyMazeLib bounds
///         fixes it (sweeps). 2026-09-30: the campaign worlds now register
///         the FAMILY-DRAW presets below (registerAll); these maze specs stay
///         for community worlds and comparison runs (registerAllMazes).
///         2026-10-04 (§7): the W2 / W5 family dailies changed (SDAILY, DMIX2)
///         and registerAll also sets each world's SOLO SKILL TARGET.
library DailySpecs {
    /// W1 Movement: exactly the PocketGP daily shape.
    function movement() internal pure returns (DailyMazeSpec memory s) {
        s.w = 11; s.h = 11; s.openPct = 40; s.goo = 3; s.boosts = 2;
    }

    /// W2 Venturi: a bigger, more corridor-y field; boost pads on the line and
    /// goo only BESIDE it (the VENTURI stripe rule, line-spread-tracks.md).
    function venturi() internal pure returns (DailyMazeSpec memory s) {
        s.w = 13; s.h = 13; s.openPct = 35; s.goo = 4; s.gooOffLine = true; s.boosts = 4;
    }

    /// W3 Jumping: hurdle rows across 1-wide corridors of the line (the jump is
    /// on the fastest route; a detour around may exist — the maze is braided).
    function jumping() internal pure returns (DailyMazeSpec memory s) {
        s.w = 11; s.h = 11; s.openPct = 30; s.goo = 2; s.boosts = 1; s.hurdles = 2;
    }

    /// W4 Shooting: crates on straight runs of the line (met head-on).
    function shooting() internal pure returns (DailyMazeSpec memory s) {
        s.w = 11; s.h = 11; s.openPct = 40; s.goo = 2; s.boosts = 1; s.crates = 3;
    }

    /// W5 Delivery (EVENT_COUNT / EV_DELIVER, carry armed): item -> deposit ->
    /// item -> deposit along the line; 60 ticks (the maze is bigger than the
    /// 44-tick W5 trial corridor).
    function delivery() internal pure returns (DailyMazeSpec memory s) {
        s.w = 11; s.h = 11; s.openPct = 40; s.goo = 1; s.items = 2; s.deposits = 2; s.maxTicks = 60;
    }

    /// W6 Farm (EVENT_COUNT / EV_HARVEST): a plot field beside the line.
    function farm() internal pure returns (DailyMazeSpec memory s) {
        s.w = 11; s.h = 11; s.openPct = 40; s.goo = 1; s.plots = 5; s.maxTicks = 40;
    }

    // ------------------------------------------------ FAMILY-DRAW presets
    // 2026-09-30 (research/dailies-difficulty.md §5): the CAMPAIGN dailies draw
    // a fresh track from the world's OWN family each day (WorldFamilyGen,
    // seeded by (world, day)) — the maze presets above stay the style specs for
    // community worlds and the generic-maze option. maxTicks per family is the
    // measured budget (§5 table).

    function _fam(uint8 f, uint16 ticks) private pure returns (DailyMazeSpec memory s) {
        s.w = 1; // DailyMazeLib.FAMILY_W: a family draw
        s.h = f; // the family id
        s.maxTicks = ticks;
    }

    function movementFamily() internal pure returns (DailyMazeSpec memory) { return _fam(1, 0); }  // W1 flow (Trial kind)
    function venturiFamily() internal pure returns (DailyMazeSpec memory) { return _fam(2, 0); }   // W2 SPEED daily (KIND_SDAILY, 2026-10-04; was KIND_STRIAL)
    function jumpingFamily() internal pure returns (DailyMazeSpec memory) { return _fam(3, 40); }  // W3 v2 hurdle family (KIND_HTRIAL2), W3 ticks
    function shootingFamily() internal pure returns (DailyMazeSpec memory) { return _fam(4, 40); } // W4 v2 crate family (KIND_CTRIAL2), W4 ticks
    function deliveryFamily() internal pure returns (DailyMazeSpec memory) { return _fam(5, 64); } // W5 two-delivery daily (KIND_DMIX2, 2026-10-04), 64 ticks
    function farmFamily() internal pure returns (DailyMazeSpec memory) { return _fam(6, 44); }     // W6 flow farm family (KIND_FTRIAL), W6 ticks (2026-10-03)

    // ------------------------------------------------ SOLO SKILL TARGETS
    // 2026-10-04 (research/dailies-difficulty.md §7): WorldLoops.setDailyTarget
    // per world, picked on calibration days by the pre-registered rule and
    // confirmed on held-out days. 0 = the legacy objective (a finish / >= 1
    // event). W1, W3 and W4 pass the skill criteria without one.
    uint16 internal constant W2_TIME_TARGET_BPS = 12_500; // finish within 1.25x the day's optimal time
    uint16 internal constant W5_MIN_DELIVERIES = 2;      // both deliveries of the day's DMIX2 draw
    uint16 internal constant W6_MIN_HARVESTS = 2;        // both plots of the day's FTRIAL draw

    function targetOf(uint256 worldIdx) internal pure returns (uint16) {
        if (worldIdx == 1) return W2_TIME_TARGET_BPS;
        if (worldIdx == 4) return W5_MIN_DELIVERIES;
        if (worldIdx == 5) return W6_MIN_HARVESTS;
        return 0;
    }

    /// Register the six FAMILY-DRAW presets on the campaign worlds (W1..W6 ids,
    /// in order) and each world's solo skill target. Content, not economics:
    /// registerDaily (the reward) and registerDailyGhost stay owner judgment
    /// calls (RegisterWorlds.s.sol notes).
    function registerAll(WorldLoops wl, uint32[6] memory ids) internal {
        wl.registerDailyMaze(ids[0], movementFamily());
        wl.registerDailyMaze(ids[1], venturiFamily());
        wl.registerDailyMaze(ids[2], jumpingFamily());
        wl.registerDailyMaze(ids[3], shootingFamily());
        wl.registerDailyMaze(ids[4], deliveryFamily());
        wl.registerDailyMaze(ids[5], farmFamily());
        for (uint256 i; i < 6; i++) wl.setDailyTarget(ids[i], targetOf(i));
    }

    /// The pre-2026-09-30 generic-maze registration (kept for comparison runs).
    function registerAllMazes(WorldLoops wl, uint32[6] memory ids) internal {
        wl.registerDailyMaze(ids[0], movement());
        wl.registerDailyMaze(ids[1], venturi());
        wl.registerDailyMaze(ids[2], jumping());
        wl.registerDailyMaze(ids[3], shooting());
        wl.registerDailyMaze(ids[4], delivery());
        wl.registerDailyMaze(ids[5], farm());
    }
}
