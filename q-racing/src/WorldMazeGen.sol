// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MazeGen} from "./MazeGen.sol";
import {TileTable} from "./TileTable.sol";
import {DailyMazeSpec} from "./DailyMazeSpec.sol";

/// @title WorldMazeGen — the daily maze in a WORLD'S style (world dailies v2)
/// @notice The PocketGP daily generator (MazeGen: carve -> braid -> open up ->
///         starts -> finish) is reused VERBATIM — its passes went private ->
///         internal and nothing else, so the PocketGP daily is byte-identical
///         (test/DailyMazeGolden.t.sol). On top of that base maze this library
///         places the world's own tile classes where they mean something:
///
///         THE DRIVING LINE. The shortest path from the better of the two
///         race starts (a 2-car head-to-head uses the first two starts in scan
///         order) to the finish. On-line content (items, deposits, crates,
///         hurdles) is spread evenly along it, at least 3 cells apart, in a
///         round-robin class order (item, deposit, crate, hurdle, ...) — so a
///         delivery maze always reads item -> deposit -> item -> deposit from
///         the start, and every deposit has an item before it on the line.
///           - crate:  a straight run (the pet meets it head-on, the W4 "dead
///                     ahead" idiom) — smashable, so the line stays open;
///           - hurdle: a straight 1-wide corridor (both side cells walls), road
///                     before and after (the jump lands on road) — the W3 row;
///           - boost:  the MazeGen rule (third cell of a straight run), kept 2+
///                     cells clear of a crate/hurdle;
///         Off-line content: plots BESIDE the line (drive in, tend, harvest),
///         reserved inert classes beside the line, goo anywhere or (Venturi)
///         only beside the line ("goo stripes are never on a line").
///
///         Returns ok=false (the roller tries the next seed) when a requested
///         class tile cannot be placed; goo, boosts and reserved tiles are best
///         effort. Solvability and learnability are judged by ClassMaze below.
library WorldMazeGen {
    uint8 internal constant BOOST = 0x30; // speed 3 (TileTable.DEFAULT_BOOST_SPEED), MazeGen's pad byte

    uint8 internal constant C_ITEM = 1;
    uint8 internal constant C_DEPOSIT = 2;
    uint8 internal constant C_CRATE = 3;
    uint8 internal constant C_HURDLE = 4;

    struct Line {
        uint16[] cells; // position p (1..n) -> cell index; [0] = the start cell
        uint8[] dirOut; // position p (0..n) -> direction to the next cell (U/D/L/R 0..3)
        uint16[] pos;   // cell -> line position (0 = off line; the start is off line)
        uint256 n;      // line cells between start and finish (both excluded)
        uint16 startCell;
    }

    function generate(DailyMazeSpec memory s, uint32 seed)
        internal
        pure
        returns (bytes memory tiles, uint8 w, uint8 h, bool ok)
    {
        w = s.w % 2 == 0 ? s.w - 1 : s.w;
        h = s.h % 2 == 0 ? s.h - 1 : s.h;
        MazeGen.Ctx memory c = MazeGen.Ctx(w, h, seed == 0 ? 1 : seed, new bytes(uint256(w) * h));
        for (uint256 i; i < c.tiles.length; i++) c.tiles[i] = bytes1(MazeGen.F_WALL);
        MazeGen._carve(c);
        MazeGen._braid(c);
        MazeGen._openUp(c, s.openPct);
        MazeGen._placeStarts(c);
        MazeGen._placeFinish(c);
        tiles = c.tiles;

        Line memory L = _line(c);
        if (L.n < 3) return (tiles, w, h, false);
        if (!_placeOnLine(c, L, s)) return (tiles, w, h, false);
        _placeBoosts(c, L, s.boosts);
        if (!_placeBeside(c, L, s.plots, TileTable.PLOT, true)) return (tiles, w, h, false);
        _placeBeside(c, L, s.reservedCount, s.reservedClass, false);
        _placeGoo(c, L, s.goo, s.gooOffLine);
        ok = true;
    }

    // ------------------------------------------------------------ the line
    function _line(MazeGen.Ctx memory c) private pure returns (Line memory L) {
        uint256 n = c.w * c.h;
        uint16[] memory dist = _bfs(c);
        // the first two starts in scan order are the 2-car race's start cells
        uint256 s0 = n;
        uint256 s1 = n;
        for (uint256 i; i < n; i++) {
            if (uint8(c.tiles[i]) & MazeGen.F_START == 0) continue;
            if (s0 == n) s0 = i;
            else { s1 = i; break; }
        }
        uint256 st = (s1 != n && dist[s1] < dist[s0]) ? s1 : s0;
        L.pos = new uint16[](n);
        L.cells = new uint16[](n);
        L.dirOut = new uint8[](n);
        L.startCell = uint16(st);
        if (st == n || dist[st] == type(uint16).max) return L;
        uint256 cur = st;
        uint256 p;
        L.cells[0] = uint16(st);
        while (dist[cur] != 0) {
            uint256 cx = cur % c.w;
            uint256 cy = cur / c.w;
            for (uint8 d; d < 4; d++) {
                (bool okS, uint256 nx, uint256 ny) = MazeGen.step(c, cx, cy, d, 1);
                if (!okS) continue;
                uint256 ni = ny * c.w + nx;
                if (dist[ni] == dist[cur] - 1) {
                    L.dirOut[p] = d;
                    cur = ni;
                    break;
                }
            }
            if (dist[cur] == 0) break; // the finish is not a line cell
            p++;
            L.cells[p] = uint16(cur);
            L.pos[cur] = uint16(p);
        }
        L.n = p;
    }

    /// Plain multi-source BFS from the finish (no classes placed yet).
    function _bfs(MazeGen.Ctx memory c) private pure returns (uint16[] memory dist) {
        uint256 n = c.w * c.h;
        dist = new uint16[](n);
        uint16[] memory q = new uint16[](n);
        uint256 head;
        uint256 tail;
        for (uint256 i; i < n; i++) {
            dist[i] = type(uint16).max;
            if (uint8(c.tiles[i]) & MazeGen.F_FINISH != 0) { dist[i] = 0; q[tail++] = uint16(i); }
        }
        while (head < tail) {
            uint256 cur = q[head++];
            for (uint8 d; d < 4; d++) {
                (bool okS, uint256 nx, uint256 ny) = MazeGen.step(c, cur % c.w, cur / c.w, d, 1);
                if (!okS) continue;
                uint256 ni = ny * c.w + nx;
                if (uint8(c.tiles[ni]) & MazeGen.F_WALL != 0 || dist[ni] != type(uint16).max) continue;
                dist[ni] = dist[cur] + 1;
                q[tail++] = uint16(ni);
            }
        }
    }

    function _straight(Line memory L, uint256 p) private pure returns (bool) {
        return L.dirOut[p - 1] == L.dirOut[p];
    }

    function _tileAt(MazeGen.Ctx memory c, Line memory L, uint256 p) private pure returns (uint8) {
        return uint8(c.tiles[L.cells[p]]);
    }

    /// Both side cells of line position p are walls (a 1-wide corridor).
    function _corridor(MazeGen.Ctx memory c, Line memory L, uint256 p) private pure returns (bool) {
        uint256 i = L.cells[p];
        uint256 x = i % c.w;
        uint256 y = i / c.w;
        uint8 d = L.dirOut[p];
        (uint8 a, uint8 b) = d < 2 ? (uint8(2), uint8(3)) : (uint8(0), uint8(1));
        (bool oka, uint256 ax, uint256 ay) = MazeGen.step(c, x, y, a, 1);
        (bool okb, uint256 bx, uint256 by) = MazeGen.step(c, x, y, b, 1);
        bool wa = !oka || uint8(c.tiles[ay * c.w + ax]) & MazeGen.F_WALL != 0;
        bool wb = !okb || uint8(c.tiles[by * c.w + bx]) & MazeGen.F_WALL != 0;
        return wa && wb;
    }

    function _fits(MazeGen.Ctx memory c, Line memory L, uint256 p, uint8 cls) private pure returns (bool) {
        if (_tileAt(c, L, p) != 0) return false;
        if (cls == C_CRATE) return _straight(L, p);
        if (cls == C_HURDLE) {
            // jump P -> over H -> N must be collinear, and land on plain road
            return _straight(L, p) && _corridor(c, L, p) && _tileAt(c, L, p - 1) == 0 && _tileAt(c, L, p + 1) == 0;
        }
        return true; // item / deposit: any plain line cell
    }

    function _placeOnLine(MazeGen.Ctx memory c, Line memory L, DailyMazeSpec memory s) private pure returns (bool) {
        uint256 k = uint256(s.items) + s.deposits + s.crates + s.hurdles;
        if (k == 0) return true;
        uint8[4] memory left = [s.items, s.deposits, s.crates, s.hurdles];
        uint256 last;
        uint256 rr;
        for (uint256 j; j < k; j++) {
            // round-robin class order: item, deposit, crate, hurdle
            uint8 cls;
            while (cls == 0) {
                if (left[rr % 4] != 0) { left[rr % 4]--; cls = uint8(rr % 4) + 1; }
                rr++;
            }
            uint256 p = (j + 1) * L.n / (k + 1);
            if (p < 2) p = 2;
            if (last != 0 && p < last + 3) p = last + 3;
            bool placed;
            for (; p + 1 <= L.n; p++) {
                if (!_fits(c, L, p, cls)) continue;
                uint8 b = cls == C_ITEM ? TileTable.PICKUP_ITEM
                    : cls == C_DEPOSIT ? TileTable.BELT
                    : cls == C_CRATE ? TileTable.CRATE
                    : TileTable.HURDLE;
                c.tiles[L.cells[p]] = bytes1(b);
                last = p;
                placed = true;
                break;
            }
            if (!placed) return false;
        }
        return true;
    }

    /// No crate/hurdle within 2 line cells of position p.
    function _clearOfBarriers(MazeGen.Ctx memory c, Line memory L, uint256 p) private pure returns (bool) {
        uint256 lo = p > 2 ? p - 2 : 1;
        uint256 hi = p + 2 > L.n ? L.n : p + 2;
        for (uint256 q = lo; q <= hi; q++) {
            uint8 b = _tileAt(c, L, q);
            if (b == TileTable.CRATE || b == TileTable.HURDLE) return false;
        }
        return true;
    }

    /// MazeGen's straight-run rule (a pad on the third cell of a straight run).
    function _placeBoosts(MazeGen.Ctx memory c, Line memory L, uint8 want) private pure {
        uint256 placed;
        uint8 lastDir = 5;
        uint256 runLen;
        for (uint256 p = 1; p <= L.n && placed < want; p++) {
            uint8 d = L.dirOut[p];
            runLen = d == lastDir ? runLen + 1 : 0;
            lastDir = d;
            if (runLen == 2 && _tileAt(c, L, p) == 0 && _clearOfBarriers(c, L, p)) {
                c.tiles[L.cells[p]] = bytes1(BOOST);
                placed++;
                runLen = 0;
            }
        }
    }

    /// An off-line plain cell next to a plain-or-content line cell (never
    /// only reachable over a hurdle).
    function _beside(MazeGen.Ctx memory c, Line memory L, uint256 i) private pure returns (bool) {
        if (uint8(c.tiles[i]) != 0 || L.pos[i] != 0) return false;
        uint256 x = i % c.w;
        uint256 y = i / c.w;
        for (uint8 d; d < 4; d++) {
            (bool okS, uint256 nx, uint256 ny) = MazeGen.step(c, x, y, d, 1);
            if (!okS) continue;
            uint256 ni = ny * c.w + nx;
            if (L.pos[ni] != 0 && uint8(c.tiles[ni]) != TileTable.HURDLE) return true;
        }
        return false;
    }

    /// Place `want` tiles of byte `b` beside the line: seeded random draws, then
    /// a scan to fill what the draws missed. Returns whether all were placed.
    function _placeBeside(MazeGen.Ctx memory c, Line memory L, uint8 want, uint8 b, bool mustPlace)
        private
        pure
        returns (bool)
    {
        if (want == 0) return true;
        uint256 placed;
        uint256 guard;
        while (placed < want && guard++ < 200) {
            uint256 i = (1 + MazeGen.rnd(c, uint32(c.h - 2))) * c.w + 1 + MazeGen.rnd(c, uint32(c.w - 2));
            if (!_beside(c, L, i)) continue;
            c.tiles[i] = bytes1(b);
            placed++;
        }
        for (uint256 i; i < c.tiles.length && placed < want; i++) {
            if (!_beside(c, L, i)) continue;
            c.tiles[i] = bytes1(b);
            placed++;
        }
        return !mustPlace || placed == want;
    }

    function _placeGoo(MazeGen.Ctx memory c, Line memory L, uint8 want, bool offLine) private pure {
        uint256 placed;
        uint256 guard;
        while (placed < want && guard++ < 400) {
            uint256 i = (1 + MazeGen.rnd(c, uint32(c.h - 2))) * c.w + 1 + MazeGen.rnd(c, uint32(c.w - 2));
            if (uint8(c.tiles[i]) != 0) continue;
            uint256 p = L.pos[i];
            if (p != 0 && (offLine || !_clearOfBarriers(c, L, p))) continue;
            c.tiles[i] = bytes1(MazeGen.F_STICKY);
            placed++;
        }
    }
}

/// @title ClassMaze — solvability + learnability of a class-bearing maze
/// @notice Learnability.aliasPct (src/MazeGen.sol) assumes "class bytes are
///         authored nowhere in a generated maze": it walks THROUGH hurdles and
///         reads a crate/hurdle byte's high nibble as a boost pad. A world's
///         daily maze does author them, so this is the class-aware twin:
///           - distances: TrackManager.addTrack's BFS exactly (crates passable,
///             hurdles non-enterable with collinear JUMP edges) — `solvable`
///             is therefore the addTrack structural check, run before addTrack
///             so a bad candidate is skipped instead of reverting the roll;
///           - observation: QRaceBase.stateHash exactly (crate/hurdle observe
///             as WALL before the TileTable ladder);
///           - optimal-move SET: the 4 moves + a JUMP bit per direction (a jump
///             is a different action from a move, so a cell whose only optimal
///             action is a jump conflicts with a same-looking move cell).
///         On a maze with no crates or hurdles every one of these reduces to
///         Learnability.aliasPct's (pinned equal in test/WorldDaily.t.sol).
library ClassMaze {
    function _blocking(uint8 b) private pure returns (bool) {
        return TileTable.movementBlocking(b);
    }

    /// The cell `d` steps from (x, y) in direction k (U/D/L/R), if in bounds.
    function _nb(uint256 w, uint256 h, uint256 x, uint256 y, uint256 k, uint256 d)
        private
        pure
        returns (bool ok, uint256 idx)
    {
        if (k == 0) {
            if (y < d) return (false, 0);
            y -= d;
        } else if (k == 1) {
            y += d;
            if (y >= h) return (false, 0);
        } else if (k == 2) {
            if (x < d) return (false, 0);
            x -= d;
        } else {
            x += d;
            if (x >= w) return (false, 0);
        }
        return (true, y * w + x);
    }

    /// QRaceBase.stateHash's per-neighbour flag at speed 1 (crate/hurdle ->
    /// WALL, then the TileTable ladder).
    function _flag(uint8 b) private pure returns (uint32) {
        if (TileTable.fireable(b) || TileTable.traversable(b) || TileTable.isWall(b)) return 0;
        if (TileTable.isSticky(b)) return 1;
        if (TileTable.speed(b) >= TileTable.DEFAULT_BOOST_SPEED) return 2;
        if (TileTable.isFinish(b)) return 3;
        if (TileTable.isPaint(b)) return 6;
        return 4;
    }

    /// TrackManager.addTrack's multi-source BFS, byte-for-byte in semantics.
    function distances(bytes memory tiles, uint256 w, uint256 h) internal pure returns (uint16[] memory dist) {
        uint256 n = w * h;
        dist = new uint16[](n);
        uint16[] memory q = new uint16[](n);
        uint256 head;
        uint256 tail;
        for (uint256 i; i < n; i++) {
            dist[i] = type(uint16).max;
            if (TileTable.isFinish(uint8(tiles[i]))) { dist[i] = 0; q[tail++] = uint16(i); }
        }
        while (head < tail) {
            uint256 cur = q[head++];
            uint16 nd = dist[cur] + 1;
            for (uint256 k; k < 4; k++) {
                (bool ok, uint256 ni) = _nb(w, h, cur % w, cur / w, k, 1);
                if (!ok) continue;
                uint8 nb = uint8(tiles[ni]);
                if (TileTable.traversable(nb)) {
                    (bool okj, uint256 ji) = _nb(w, h, cur % w, cur / w, k, 2);
                    if (!okj || _blocking(uint8(tiles[ji])) || dist[ji] != type(uint16).max) continue;
                    dist[ji] = nd;
                    q[tail++] = uint16(ji);
                    continue;
                }
                if (_blocking(nb) || dist[ni] != type(uint16).max) continue;
                dist[ni] = nd;
                q[tail++] = uint16(ni);
            }
        }
    }

    /// QRaceBase.stateHash at speed 1 (crate/hurdle -> WALL, then the ladder).
    function stateHash(bytes memory tiles, uint256 w, uint256 h, uint256 x, uint256 y)
        internal
        pure
        returns (uint32 key)
    {
        for (uint256 k; k < 4; k++) {
            (bool ok, uint256 ni) = _nb(w, h, x, y, k, 1);
            if (ok) key |= _flag(uint8(tiles[ni])) << (k * 4);
        }
    }

    /// (every start reaches a finish, aliasing percent 0-100).
    function analyze(bytes memory tiles, uint8 w_, uint8 h_) internal pure returns (bool solvable, uint256 aliasPct) {
        uint256 w = w_;
        uint256 h = h_;
        uint256 n = w * h;
        uint16[] memory dist = distances(tiles, w, h);
        bool anyStart;
        solvable = true;
        for (uint256 i; i < n; i++) {
            if (!TileTable.isStart(uint8(tiles[i]))) continue;
            anyStart = true;
            if (dist[i] == type(uint16).max) solvable = false;
        }
        solvable = solvable && anyStart;
        (uint32[] memory hashes, uint8[] memory optMask, uint256 m) = cells(tiles, w, h, dist);
        if (m == 0) return (solvable, 100);
        aliasPct = _conflicted(hashes, optMask, m) * 100 / m;
    }

    /// (hash, optimal-action SET) of every reachable, non-finish, enterable
    /// cell with a progress action; m = how many. One pass per cell over its
    /// 4 neighbours builds both the observation (stateHash) and the 8 action
    /// targets (4 moves + 4 jumps), packed 16 bits each — no per-cell memory.
    function cells(bytes memory tiles, uint256 w, uint256 h, uint16[] memory dist)
        internal
        pure
        returns (uint32[] memory hashes, uint8[] memory optMask, uint256 m)
    {
        uint256 n = w * h;
        hashes = new uint32[](n);
        optMask = new uint8[](n);
        uint256 NONE = type(uint16).max;
        for (uint256 i; i < n; i++) {
            uint8 b = uint8(tiles[i]);
            uint256 di = dist[i];
            if (di == NONE || _blocking(b) || TileTable.isFinish(b)) continue;
            uint256 cx = i % w;
            uint256 cy = i / w;
            uint256 nd = type(uint128).max; // 8 x 16-bit targets, all NONE
            uint32 key;
            uint256 bd = di;
            for (uint256 k; k < 4; k++) {
                (bool ok, uint256 ni) = _nb(w, h, cx, cy, k, 1);
                if (!ok) continue;
                uint8 nb = uint8(tiles[ni]);
                key |= _flag(nb) << (k * 4);
                uint256 t = NONE;
                uint256 slot = k;
                if (TileTable.traversable(nb)) {
                    (bool okj, uint256 ji) = _nb(w, h, cx, cy, k, 2);
                    if (okj && !_blocking(uint8(tiles[ji]))) { t = dist[ji]; slot = 4 + k; }
                } else if (!_blocking(nb)) {
                    t = dist[ni];
                }
                if (t == NONE) continue;
                nd = (nd & ~(NONE << (slot * 16))) | (t << (slot * 16));
                if (t < bd) bd = t;
            }
            if (bd >= di) continue; // no progress action (dead cell)
            uint8 mask;
            for (uint256 k; k < 8; k++) if ((nd >> (k * 16)) & NONE == bd) mask |= uint8(1 << k);
            hashes[m] = key;
            optMask[m] = mask;
            m++;
        }
    }

    /// Cells i with some j sharing i's hash whose optimal-move set is DISJOINT
    /// from i's — Learnability's O(m^2) pair scan, in O(m) (it dominated a
    /// roll's gas: ~3.8M of ~4.9M per 13x13 candidate). Cells are grouped by
    /// hash in an open-addressed table, each group keeping a bitmap of the move
    /// sets present in it (sets are 8-bit, nonzero); cell i conflicts iff its
    /// group holds a set in D(mask_i) = {v : v & mask_i == 0}. Including i in
    /// its own group is harmless: mask_i & mask_i != 0. Pinned equal to the
    /// pair scan in test/WorldDaily.t.sol.
    function _conflicted(uint32[] memory hashes, uint8[] memory optMask, uint256 m)
        private
        pure
        returns (uint256 conflicted)
    {
        uint256 size = 64;
        while (size < 2 * m) size <<= 1; // load factor <= 1/2
        uint32[] memory keys = new uint32[](size);
        uint256[] memory present = new uint256[](size);
        uint16[] memory slotOf = new uint16[](m);
        for (uint256 i; i < m; i++) {
            uint32 key = hashes[i] + 1; // 0 marks an empty slot
            uint256 s = (uint256(key) * 0x9E3779B1 >> 11) & (size - 1);
            while (keys[s] != 0 && keys[s] != key) s = (s + 1) & (size - 1);
            keys[s] = key;
            present[s] |= uint256(1) << optMask[i];
            slotOf[i] = uint16(s);
        }
        uint256[] memory disjoint = new uint256[](256); // D(mask), bit 0 = computed
        for (uint256 i; i < m; i++) {
            uint8 mi = optMask[i];
            uint256 dm = disjoint[mi];
            if (dm == 0) {
                dm = 1;
                for (uint256 v = 1; v < 256; v++) if (v & mi == 0) dm |= uint256(1) << v;
                disjoint[mi] = dm;
            }
            if (present[slotOf[i]] & dm != 0) conflicted++;
        }
    }
}
