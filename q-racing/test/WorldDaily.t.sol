// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {MazeGen, Learnability} from "../src/MazeGen.sol";
import {TileTable} from "../src/TileTable.sol";
import {WorldDailyMaze} from "../src/WorldDailyMaze.sol";
import {WorldMazeGen, ClassMaze} from "../src/WorldMazeGen.sol";
import {DailyMazeSpec, DailyMazeLib} from "../src/DailyMazeSpec.sol";
import {DailySpecs} from "../script/DailySpecs.sol";

/// Dailies v2 — the WORLD daily maze generator (src/WorldMazeGen.sol, rolled by
/// src/WorldDailyMaze.sol). Pins: the class-aware aliasing scan equals
/// Learnability on plain mazes; each shipped world style rolls a valid maze on
/// (almost) every day, deterministic from (world, day), with the world's class
/// tiles where the style says (counts, line order, jumpability, beside-the-line),
/// solvable by addTrack; and a roll's gas.
contract WorldDailyGenTest is Test {
    uint32 constant DAY0 = 20_700;
    uint256 constant DAYS = 30;

    function _norm(uint8 v) internal pure returns (uint256) {
        return v % 2 == 0 ? v - 1 : v;
    }

    /// On a maze with no crates/hurdles, ClassMaze's BFS, hash and move sets
    /// all reduce to Learnability's: identical aliasPct on 48 PocketGP mazes.
    function test_classAlias_equals_learnability_on_plain_mazes() public pure {
        for (uint256 i; i < 48; i++) {
            uint32 seed = uint32(uint256(keccak256(abi.encodePacked("maze-runners-daily", uint32(DAY0 + i / 6), i % 6))));
            bytes memory t = MazeGen.generate(11, 11, seed);
            (bool solvable, uint256 a) = ClassMaze.analyze(t, 11, 11);
            assertTrue(solvable, "a PocketGP maze is solvable");
            assertEq(a, Learnability.aliasPct(t, 11, 11), "class-aware alias == Learnability on plain mazes");
        }
    }

    /// The O(m) grouped conflict count equals Learnability's O(m^2) pair scan
    /// on class-bearing mazes of every style (and a jump-heavy 15x15).
    function test_fast_conflict_scan_equals_pair_scan() public pure {
        DailyMazeSpec[7] memory ss = [
            DailySpecs.movement(), DailySpecs.venturi(), DailySpecs.jumping(), DailySpecs.shooting(),
            DailySpecs.delivery(), DailySpecs.farm(), DailySpecs.jumping()
        ];
        ss[6].w = 13; ss[6].h = 13; ss[6].hurdles = 3; ss[6].crates = 3;
        for (uint256 k; k < ss.length; k++) {
            for (uint256 a; a < 6; a++) {
                (bytes memory t, uint8 w, uint8 h, bool ok) =
                    WorldMazeGen.generate(ss[k], uint32(uint256(keccak256(abi.encodePacked("eq", k, a)))));
                if (!ok) continue;
                uint16[] memory dist = ClassMaze.distances(t, w, h);
                (uint32[] memory hs, uint8[] memory ms, uint256 m) = ClassMaze.cells(t, w, h, dist);
                uint256 c;
                for (uint256 i; i < m; i++) {
                    for (uint256 j; j < m; j++) {
                        if (i != j && hs[i] == hs[j] && (ms[i] & ms[j]) == 0) { c++; break; }
                    }
                }
                (, uint256 al) = ClassMaze.analyze(t, w, h);
                assertEq(al, m == 0 ? 100 : c * 100 / m, "grouped scan == pair scan");
            }
        }
    }

    struct Stats {
        uint256 ok;
        uint256 lowAlias;
        uint256 aliasSum;
        uint256 gasMax;
        uint256 gasSum;
    }

    function _rollStyle(string memory name, DailyMazeSpec memory s) internal returns (Stats memory st) {
        TrackManager tm = new TrackManager();
        WorldDailyMaze dm = new WorldDailyMaze(tm);
        tm.setAuthor(address(dm), true);
        dm.setRoller(address(this), true);
        // an independent second deployment: the maze is a pure function of
        // (space, world, day) — same tiles on both
        TrackManager tm2 = new TrackManager();
        WorldDailyMaze dm2 = new WorldDailyMaze(tm2);
        tm2.setAuthor(address(dm2), true);
        dm2.setRoller(address(this), true);
        for (uint32 d = DAY0; d < DAY0 + DAYS; d++) {
            vm.warp(uint256(d) * 1 days + 7_200);
            uint256 g0 = gasleft();
            (bool ok, uint256 id) = dm.roll(1, 7, s);
            uint256 g = g0 - gasleft();
            if (g > st.gasMax) st.gasMax = g;
            st.gasSum += g;
            // stored once per (world, day): a second call is a read
            (bool ok2, uint256 id2) = dm.roll(1, 7, s);
            assertEq(ok2, ok);
            assertEq(id2, id);
            if (!ok) continue;
            st.ok++;
            uint8 al = dm.aliasOf(address(this), 7, d);
            st.aliasSum += al;
            if (al <= 25) st.lowAlias++;
            (uint8 w, uint8 h,, bytes memory tiles,,) = tm.getTrack(id);
            (, uint256 idB) = dm2.roll(1, 7, s);
            (,,, bytes memory tilesB,,) = tm2.getTrack(idB);
            assertEq(keccak256(tiles), keccak256(tilesB), "deterministic from (world, day)");
            assertEq(w, _norm(s.w));
            assertEq(h, _norm(s.h));
            _checkStyle(s, tiles, w, h);
        }
        // a different world on the same day gets a different maze
        vm.warp(uint256(DAY0) * 1 days + 7_200);
        (bool okA, uint256 a1) = dm.roll(1, 8, s);
        (bool okB, uint256 b1) = dm.roll(1, 7, s);
        if (okA && okB) {
            (,,, bytes memory ta,,) = tm.getTrack(a1);
            (,,, bytes memory tb,,) = tm.getTrack(b1);
            assertTrue(keccak256(ta) != keccak256(tb), "world id is in the seed");
        }
        console.log(name);
        console.log("  valid days / 30          ", st.ok);
        console.log("  alias <= 25 days         ", st.lowAlias);
        console.log("  mean alias x10           ", st.ok == 0 ? 0 : st.aliasSum * 10 / st.ok);
        console.log("  roll gas max             ", st.gasMax);
        console.log("  roll gas mean            ", st.gasSum / DAYS);
    }

    function _count(bytes memory t, uint8 b) internal pure returns (uint256 c) {
        for (uint256 i; i < t.length; i++) if (uint8(t[i]) == b) c++;
    }

    function _checkStyle(DailyMazeSpec memory s, bytes memory t, uint8 w, uint8 h) internal pure {
        assertEq(_count(t, TileTable.CRATE), s.crates, "crates placed");
        assertEq(_count(t, TileTable.HURDLE), s.hurdles, "hurdles placed");
        assertEq(_count(t, TileTable.PICKUP_ITEM), s.items, "items placed");
        assertEq(_count(t, TileTable.BELT), s.deposits, "deposits placed");
        assertEq(_count(t, TileTable.PLOT), s.plots, "plots placed");
        assertTrue(_count(t, 0x30) <= s.boosts, "boosts bounded");
        uint16[] memory dist = ClassMaze.distances(t, w, h);
        uint256 maxItem;
        uint256 minDep = type(uint256).max;
        for (uint256 i; i < t.length; i++) {
            uint8 b = uint8(t[i]);
            if (b == TileTable.PICKUP_ITEM || b == TileTable.BELT || b == TileTable.PLOT || b == TileTable.CRATE) {
                assertTrue(dist[i] != type(uint16).max, "class tile reachable");
            }
            if (b == TileTable.PICKUP_ITEM && dist[i] > maxItem) maxItem = dist[i];
            if (b == TileTable.BELT && dist[i] < minDep) minDep = dist[i];
            if (b == TileTable.HURDLE) _checkHurdle(t, w, i);
            if (b == TileTable.PLOT) assertTrue(_touchesRoad(t, w, i), "plot beside the line");
        }
        // delivery: an item sits further from the finish than a deposit on the
        // line — reachable in order start -> item -> deposit
        if (s.items != 0) assertTrue(maxItem > minDep, "an item precedes a deposit");
    }

    /// A hurdle sits in a 1-wide corridor with road on both ends of the jump.
    function _checkHurdle(bytes memory t, uint8 w, uint256 i) internal pure {
        uint256 x = i % w;
        uint256 y = i / w;
        bool vert = !TileTable.movementBlocking(uint8(t[(y - 1) * w + x]))
            && !TileTable.movementBlocking(uint8(t[(y + 1) * w + x]));
        bool horiz = !TileTable.movementBlocking(uint8(t[y * w + x - 1]))
            && !TileTable.movementBlocking(uint8(t[y * w + x + 1]));
        assertTrue(vert || horiz, "hurdle has road on both jump ends");
        if (vert) {
            assertTrue(TileTable.isWall(uint8(t[y * w + x - 1])) && TileTable.isWall(uint8(t[y * w + x + 1])), "corridor");
        } else {
            assertTrue(TileTable.isWall(uint8(t[(y - 1) * w + x])) && TileTable.isWall(uint8(t[(y + 1) * w + x])), "corridor");
        }
    }

    function _touchesRoad(bytes memory t, uint8 w, uint256 i) internal pure returns (bool) {
        uint256[4] memory nb = [i - w, i + w, i - 1, i + 1];
        for (uint256 k; k < 4; k++) {
            if (!TileTable.movementBlocking(uint8(t[nb[k]]))) return true;
        }
        return false;
    }

    function test_style_movement() public {
        Stats memory st = _rollStyle("W1 movement", DailySpecs.movement());
        assertGe(st.ok, 29);
        assertLt(st.gasMax, 15_000_000, "roll < 15M gas");
    }

    function test_style_venturi() public {
        Stats memory st = _rollStyle("W2 venturi", DailySpecs.venturi());
        assertGe(st.ok, 29);
        assertLt(st.gasMax, 15_000_000, "roll < 15M gas");
    }

    function test_style_jumping() public {
        Stats memory st = _rollStyle("W3 jumping", DailySpecs.jumping());
        assertGe(st.ok, 27);
        assertLt(st.gasMax, 15_000_000, "roll < 15M gas");
    }

    function test_style_shooting() public {
        Stats memory st = _rollStyle("W4 shooting", DailySpecs.shooting());
        assertGe(st.ok, 27);
        assertLt(st.gasMax, 15_000_000, "roll < 15M gas");
    }

    function test_style_delivery() public {
        Stats memory st = _rollStyle("W5 delivery", DailySpecs.delivery());
        assertGe(st.ok, 27);
        assertLt(st.gasMax, 15_000_000, "roll < 15M gas");
    }

    function test_style_farm() public {
        Stats memory st = _rollStyle("W6 farm", DailySpecs.farm());
        assertGe(st.ok, 27);
        assertLt(st.gasMax, 15_000_000, "roll < 15M gas");
    }

    /// Worst case the bounds admit (13x13, least openness, densest load).
    function test_style_max_bounds_gas() public {
        DailyMazeSpec memory s;
        s.w = 13; s.h = 13; s.openPct = 25; s.goo = 6; s.boosts = 4; s.crates = 3; s.hurdles = 3;
        s.plots = 8; s.reservedClass = 0x50; s.reservedCount = 6;
        Stats memory st = _rollStyle("MAX bounds 13x13", s);
        assertLt(st.gasMax, 15_000_000, "roll < 15M gas at the bounds");
        // the all-6-attempts case: every candidate places (no class tiles) and
        // the least openness keeps aliasing high, so most days try all 6
        DailyMazeSpec memory p;
        p.w = 13; p.h = 13; p.openPct = 25; p.goo = 6; p.boosts = 4; p.plots = 8;
        p.reservedClass = 0x50; p.reservedCount = 6;
        st = _rollStyle("WORST attempts 13x13 open 25", p);
        assertLt(st.gasMax, 15_000_000, "roll < 15M gas, all attempts");
    }

    function test_validate_bounds() public pure {
        DailyMazeSpec memory s = DailySpecs.movement();
        bytes memory none;
        assertTrue(DailyMazeLib.validate(s, 0, 0, false, none, true));
        DailyMazeSpec memory z;
        assertTrue(DailyMazeLib.validate(z, 0, 0, false, none, true), "all-zero = legacy daily");
        z.goo = 1;
        assertFalse(DailyMazeLib.validate(z, 0, 0, false, none, true), "half-configured");
        s.w = 17;
        assertFalse(DailyMazeLib.validate(s, 0, 0, false, none, true), "too big");
        s = DailySpecs.delivery();
        assertFalse(DailyMazeLib.validate(s, 2, 3, false, hex"90a0", true), "items need carry");
        assertTrue(DailyMazeLib.validate(s, 2, 3, true, hex"90a0", true));
        assertFalse(DailyMazeLib.validate(s, 2, 3, true, hex"90", true), "deposit class undeclared");
        s.deposits = 0;
        assertFalse(DailyMazeLib.validate(s, 2, 3, true, hex"90a0", true), "items without deposits");
        s = DailySpecs.farm();
        s.plots = 0;
        assertFalse(DailyMazeLib.validate(s, 2, 2, false, hex"d0", true), "EVENT_COUNT harvest needs plots");
        s = DailySpecs.shooting();
        assertFalse(DailyMazeLib.validate(s, 0, 0, false, none, true), "crates undeclared (community)");
        assertTrue(DailyMazeLib.validate(s, 0, 0, false, none, false), "campaign: always-live crate row");
        s.reservedClass = 0x90; s.reservedCount = 1;
        assertFalse(DailyMazeLib.validate(s, 0, 0, false, none, false), "a carry tile is not a reserved extra");
        s.reservedClass = 0x50;
        assertTrue(DailyMazeLib.validate(s, 0, 0, false, none, false));
        s.crates = 4; s.hurdles = 3;
        assertFalse(DailyMazeLib.validate(s, 0, 0, false, none, false), "on-line load bounded");
    }
}
