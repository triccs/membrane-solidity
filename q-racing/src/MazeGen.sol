// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TileTable} from "./TileTable.sol";

/// @title MazeGen — on-chain maze authoring for the daily track.
/// @notice Solidity port of the JS maze author used for the fixed tier tracks:
///         an iterative recursive-backtracker on odd cells, then "braiding"
///         (opening dead ends into loops), then goo/boost/start/finish
///         placement. Iterative because the EVM has no cheap recursion, and
///         split into small functions over a context struct because via_ir
///         runs out of stack otherwise.
///
///         LEARNABILITY. A car sees only its 4 neighbours, so if two tiles
///         share a state hash but need DIFFERENT optimal moves, no memoryless
///         policy can get both right — that aliasing is what makes some mazes
///         unlearnable ping-pong traps. Running the learner to check is far too
///         expensive on-chain (~1,280 training races per candidate), but the
///         aliasing itself is computable in O(cells), and it predicts the
///         outcome sharply. Measured over 24 random daily-shaped mazes, 6
///         independently trained brains each:
///
///             aliasing <= 24%   ->  87% of brains converged
///             aliasing 25-37%   ->  10%
///             aliasing >= 64%   ->   2%
///
///         So `aliasPct` below is a cheap on-chain admissibility test, and the
///         daily maze re-rolls until a seed passes it.
library MazeGen {
    uint8 internal constant F_WALL = 1;
    uint8 internal constant F_STICKY = 2;
    uint8 internal constant F_FINISH = 4;
    uint8 internal constant F_START = 8;
    /// Share of interior walls knocked out after braiding. Measured on THIS
    /// generator (40 seeds, 11x11) — openness is the dominant driver of the
    /// aliasing that makes a maze unlearnable:
    ///   open 20% -> 37% of seeds clear the bar (mean alias 37%)
    ///   open 30% -> 57%                        (26%)
    ///   open 40% -> 70%                        (18%)   <-- chosen
    ///   open 60% -> 85%                        ( 8%)   but barely a maze
    /// At 40%, best-of-6 re-rolls clears the bar on ~99.9% of days.
    uint256 internal constant OPEN_PCT = 40;

    /// The carve/braid/openUp/starts/finish passes (and rnd/step) are
    /// `internal` so the world-dailies generator (src/WorldMazeGen.sol) reuses
    /// them verbatim; generate() itself is untouched and the PocketGP daily is
    /// byte-identical (test/DailyMazeGolden.t.sol pins it).
    struct Ctx {
        uint256 w;
        uint256 h;
        uint32 rng;
        bytes tiles;
    }

    function rnd(Ctx memory c, uint32 n) internal pure returns (uint256) {
        unchecked { c.rng = 1103515245 * c.rng + 12345; }
        return uint256(c.rng % n);
    }
    function at(Ctx memory c, uint256 x, uint256 y) private pure returns (uint8) {
        return uint8(c.tiles[y * c.w + x]);
    }
    function set(Ctx memory c, uint256 x, uint256 y, uint8 v) private pure {
        c.tiles[y * c.w + x] = bytes1(v);
    }
    /// step `k` cells in direction d; returns (ok, x, y) with bounds already
    /// constrained to the interior ring so callers never index the border
    function step(Ctx memory c, uint256 x, uint256 y, uint8 d, uint256 k)
        internal pure returns (bool ok, uint256 nx, uint256 ny)
    {
        if (d == 0) { if (y < k + 1) return (false, 0, 0); ny = y - k; nx = x; }
        else if (d == 1) { ny = y + k; nx = x; if (ny + 1 >= c.h) return (false, 0, 0); }
        else if (d == 2) { if (x < k + 1) return (false, 0, 0); nx = x - k; ny = y; }
        else { nx = x + k; ny = y; if (nx + 1 >= c.w) return (false, 0, 0); }
        ok = true;
    }

    function generate(uint8 w_, uint8 h_, uint32 seed) internal pure returns (bytes memory) {
        return generate(w_, h_, seed, OPEN_PCT);
    }

    /// openPct: share of remaining interior walls knocked out after braiding.
    function generate(uint8 w_, uint8 h_, uint32 seed, uint256 openPct) internal pure returns (bytes memory) {
        uint256 w = w_ % 2 == 0 ? w_ - 1 : w_;
        uint256 h = h_ % 2 == 0 ? h_ - 1 : h_;
        require(w >= 7 && h >= 7 && w <= 21 && h <= 21, "dims");

        Ctx memory c = Ctx(w, h, seed == 0 ? 1 : seed, new bytes(w * h));
        for (uint256 i; i < w * h; i++) c.tiles[i] = bytes1(F_WALL);

        _carve(c);
        _braid(c);
        _openUp(c, openPct);
        _placeStarts(c);
        _placeFinish(c);
        _sprinkle(c);
        return c.tiles;
    }

    /// iterative recursive-backtracker over odd cells
    function _carve(Ctx memory c) internal pure {
        uint16[] memory stack = new uint16[](c.w * c.h);
        uint256 sp;
        set(c, 1, c.h - 2, 0);
        stack[sp++] = uint16((c.h - 2) * c.w + 1);
        while (sp > 0) {
            uint256 cur = stack[sp - 1];
            uint256 cx = cur % c.w;
            uint256 cy = cur / c.w;
            uint8[4] memory opts;
            uint256 nOpts;
            for (uint8 d; d < 4; d++) {
                (bool ok, uint256 nx, uint256 ny) = step(c, cx, cy, d, 2);
                if (!ok || nx == 0 || ny == 0) continue;
                if (at(c, nx, ny) & F_WALL == 0) continue;
                opts[nOpts++] = d;
            }
            if (nOpts == 0) { sp--; continue; }
            uint8 dir = opts[rnd(c, uint32(nOpts))];
            (, uint256 wx, uint256 wy) = step(c, cx, cy, dir, 1);
            (, uint256 tx, uint256 ty) = step(c, cx, cy, dir, 2);
            set(c, wx, wy, 0);
            set(c, tx, ty, 0);
            stack[sp++] = uint16(ty * c.w + tx);
        }
    }

    /// Open EVERY dead end into a loop. Measured over 40 seeds at 11x11:
    /// openness is the dominant driver of aliasing — full braiding plus the
    /// extra-openings pass below takes the share of mazes clearing the
    /// learnability bar from 20% to 55%, and mean aliasing from 50% to 23%.
    function _braid(Ctx memory c) internal pure {
        for (uint256 y = 1; y + 1 < c.h; y++) {
            for (uint256 x = 1; x + 1 < c.w; x++) {
                if (at(c, x, y) & F_WALL != 0) continue;
                if (_wallCount(c, x, y) != 3) continue;
                for (uint8 k; k < 4; k++) {
                    uint8 d = uint8((rnd(c, 4) + k) % 4);
                    (bool ok1, uint256 nx, uint256 ny) = step(c, x, y, d, 1);
                    (bool ok2, uint256 fx, uint256 fy) = step(c, x, y, d, 2);
                    if (!ok1 || !ok2 || nx == 0 || ny == 0 || fx == 0 || fy == 0) continue;
                    if (at(c, nx, ny) & F_WALL == 0) continue;
                    if (at(c, fx, fy) & F_WALL != 0) continue;
                    set(c, nx, ny, 0);
                    break;
                }
            }
        }
    }
    /// Knock out a fraction of remaining interior walls. Two corridors that
    /// look identical to a 4-neighbour sensor are what make a maze unlearnable;
    /// opening the place up gives tiles more distinguishable surroundings.
    function _openUp(Ctx memory c, uint256 openPct) internal pure {
        for (uint256 y = 1; y + 1 < c.h; y++) {
            for (uint256 x = 1; x + 1 < c.w; x++) {
                if (at(c, x, y) & F_WALL == 0) continue;
                if (rnd(c, 100) < openPct) set(c, x, y, 0);
            }
        }
    }

    function _wallCount(Ctx memory c, uint256 x, uint256 y) private pure returns (uint256 n) {
        for (uint8 d; d < 4; d++) {
            (bool ok, uint256 nx, uint256 ny) = step(c, x, y, d, 1);
            if (!ok || at(c, nx, ny) & F_WALL != 0) n++;
        }
    }

    function _placeStarts(Ctx memory c) internal pure {
        uint256 placed;
        uint256 y = c.h - 2;
        while (placed < 4) {
            for (uint256 x = 1; x + 1 < c.w && placed < 4; x++) {
                if (at(c, x, y) != 0) continue;
                set(c, x, y, F_START);
                placed++;
            }
            if (y == 1) break;
            y--;
        }
        require(placed == 4, "starts");
    }

    function _placeFinish(Ctx memory c) internal pure {
        for (uint256 y = 1; y + 1 < c.h; y++) {
            uint256 x = c.w - 2;
            while (x >= 1) {
                if (at(c, x, y) == 0) { set(c, x, y, F_FINISH); return; }
                if (x == 1) break;
                x--;
            }
        }
        revert("finish");
    }

    function _sprinkle(Ctx memory c) private pure {
        uint256 goo;
        uint256 guard;
        while (goo < 3 && guard++ < 400) {
            uint256 x = 1 + rnd(c, uint32(c.w - 2));
            uint256 y = 1 + rnd(c, uint32(c.h - 2));
            if (at(c, x, y) != 0) continue;
            set(c, x, y, F_STICKY);
            goo++;
        }
        _placeBoostsOnLine(c);
    }

    /// Boost pads only matter if a car meets one on its way to the finish, and
    /// pets can only learn to use them when they sit at the head of a straight
    /// run. Scattering pads at random left them unused (measured 0.00 pad
    /// touches per race on one tier map). So: walk the shortest path from the
    /// best start and drop pads where it runs straight.
    function _placeBoostsOnLine(Ctx memory c) private pure {
        uint256 n = c.w * c.h;
        uint16[] memory dist = new uint16[](n);
        uint16[] memory q = new uint16[](n);
        uint256 head; uint256 tail;
        for (uint256 i; i < n; i++) {
            dist[i] = type(uint16).max;
            if (uint8(c.tiles[i]) & F_FINISH != 0) { dist[i] = 0; q[tail++] = uint16(i); }
        }
        while (head < tail) {
            uint256 cur = q[head++];
            uint256 cx = cur % c.w; uint256 cy = cur / c.w;
            uint16 nd = dist[cur] + 1;
            for (uint8 d; d < 4; d++) {
                (bool ok, uint256 nx, uint256 ny) = step(c, cx, cy, d, 1);
                if (!ok) continue;
                uint256 ni = ny * c.w + nx;
                if (uint8(c.tiles[ni]) & F_WALL != 0 || dist[ni] != type(uint16).max) continue;
                dist[ni] = nd; q[tail++] = uint16(ni);
            }
        }
        uint256 cxp; uint256 cyp; uint16 bestD = type(uint16).max;
        for (uint256 i; i < n; i++) {
            if (uint8(c.tiles[i]) & F_START == 0) continue;
            if (dist[i] < bestD) { bestD = dist[i]; cxp = i % c.w; cyp = i / c.w; }
        }
        if (bestD == type(uint16).max) return;
        uint256 placed; uint8 lastDir = 5; uint256 runLen;
        for (uint256 hops; hops < n && placed < 2; hops++) {
            uint16 here = dist[cyp * c.w + cxp];
            if (here == 0) break;
            uint8 bd = 5; uint256 bx; uint256 by; uint16 bdist = here;
            for (uint8 d; d < 4; d++) {
                (bool ok, uint256 nx, uint256 ny) = step(c, cxp, cyp, d, 1);
                if (!ok || uint8(c.tiles[ny * c.w + nx]) & F_WALL != 0) continue;
                if (dist[ny * c.w + nx] < bdist) { bdist = dist[ny * c.w + nx]; bd = d; bx = nx; by = ny; }
            }
            if (bd == 5) break;
            runLen = (bd == lastDir) ? runLen + 1 : 0;
            lastDir = bd;
            if (runLen == 2 && at(c, cxp, cyp) == 0) { set(c, cxp, cyp, uint8(3 << 4)); placed++; runLen = 0; }
            cxp = bx; cyp = by;
        }
    }

}


// ---------------------------------------------------------------------------

/// @title Learnability — cheap on-chain admissibility test for a generated maze.
/// @notice Measures state aliasing: the share of reachable tiles whose 4-
///         neighbour state hash also occurs on some other tile that needs a
///         DIFFERENT optimal move. High aliasing means a memoryless learner
///         cannot represent a correct policy, however long it trains.
library Learnability {
    // L2 step 1 (research/l2-rules-as-data.md): the tile flag constants and the
    // observation ladder below are no longer a private COPY of the engine's tile
    // semantics — every flag/affordance/speed read routes through TileTable, the
    // default tile-class table, so this authoring-time scorer can never drift
    // from what the engine actually observes (the QUADSTART mis-scoring bug that
    // stateHash's docstring records was exactly such a drift). The two byte
    // markers below (NORMAL_ROAD / PAINT_ROAD) are AUTHORING-heuristic constants,
    // not tile-class identity, and stay local — TileTable has no such row (see
    // aliasCap).

    /// Admissibility caps for aliasPct. UNPAINTED submissions keep the historic
    /// 25 bar (measured: aliasing <=24% -> 87% of brains converge). PAINTED
    /// submissions — tracks that use the direction-parity texture (a canonical
    /// 0x00 paint tile) — get a looser 40 bar: with paint-aware hashing the
    /// measured-learnable painted corpus scores 0 (QUADSTART-M / QMGOO /
    /// QMFORK15 / TWINFORK) up to 31 (QUADSTART, the 5/6 marginal design),
    /// while the unpainted symmetric control SYMBARE (0/6, unlearnable) scores
    /// 70 and is still rejected at 25. Paint is a deliberate authoring signal;
    /// its residual plain-corridor aliasing is the tolerable kind Q-learning
    /// absorbs. See research/track-authoring-rules.md (Tier-A miscalibration
    /// note) — "keep 25 for unpainted submissions."
    uint256 internal constant BASE_MAX_ALIAS = 25;
    uint256 internal constant PAINTED_MAX_ALIAS = 40;
    uint8 internal constant NORMAL_ROAD = 0x10; // hand-authored plain road byte
    uint8 internal constant PAINT_ROAD = 0x00;  // direction-parity accent byte

    /// The applicable aliasPct cap for a track. The looser 40 bar is reserved
    /// for tracks that use paint as a direction-parity ACCENT — i.e. that carry
    /// BOTH a plain-road tile (0x10) and a paint tile (0x00). Paint only
    /// disambiguates when it CONTRASTS with normal road; a maze whose every
    /// corridor is the same byte (the MazeGen generator paves with 0x00, the
    /// daily/workshop random mazes) gains nothing from it and stays on the
    /// strict 25 bar. That keeps "25 for unpainted submissions" honest while
    /// admitting the measured-learnable painted corpus.
    function aliasCap(bytes memory tiles) internal pure returns (uint256) {
        bool hasNormal;
        bool hasPaint;
        for (uint256 i; i < tiles.length; i++) {
            uint8 b = uint8(tiles[i]);
            if (b == NORMAL_ROAD) hasNormal = true;
            else if (b == PAINT_ROAD) hasPaint = true;
        }
        return (hasNormal && hasPaint) ? PAINTED_MAX_ALIAS : BASE_MAX_ALIAS;
    }

    /// Exactly QRaceEngine.stateHash at speed 1 — including the D12 PAINT flag
    /// (6). Paint tiles (zero speed nibble, physics = road, distinct look) are
    /// what make direction-parity multi-start geometry learnable, so the
    /// engine's real observation distinguishes them. The old copy of this
    /// function collapsed paint into Normal (4), so it UNDER-CREDITED paint and
    /// scored the measured-learnable QUADSTART family at aliasPct 75/73 — cells
    /// the engine tells apart were counted as action-conflicts here. Matching
    /// the engine's flag set (Wall=0 Sticky=1 Boost=2 Finish=3 Normal=4
    /// Paint=6) is the fix: painted direction-parity cells now hash apart, so
    /// they no longer register as conflicts. Boost is `speed >= 3` (was `> 3`),
    /// also to match QRaceEngine.stateHash exactly.
    function stateHash(bytes memory tiles, uint256 w, uint256 h, uint256 x, uint256 y)
        internal pure returns (uint32 key)
    {
        for (uint256 i; i < 4; i++) {
            int256 tx = int256(x); int256 ty = int256(y);
            if (i == 0) ty -= 1; else if (i == 1) ty += 1; else if (i == 2) tx -= 1; else tx += 1;
            uint32 flag;
            if (tx < 0 || ty < 0 || uint256(tx) >= w || uint256(ty) >= h) flag = 0;
            else {
                uint8 b = uint8(tiles[uint256(ty) * w + uint256(tx)]);
                // The ladder ORDER + flag ALPHABET (0..6) stay engine truth (the
                // sense encoder, per l2-rules-as-data.md); only the per-row
                // predicates are TileTable reads. Byte-exact mirror of
                // QRaceEngine.stateHash minus the crate/hurdle prefix (class
                // bytes are authored nowhere in a generated maze).
                if (TileTable.isWall(b)) flag = 0;
                else if (TileTable.isSticky(b)) flag = 1;
                else if (TileTable.speed(b) >= TileTable.DEFAULT_BOOST_SPEED) flag = 2;
                else if (TileTable.isFinish(b)) flag = 3;
                else if (TileTable.isPaint(b)) flag = 6; // paint (D12): road physics, distinct look
                else flag = 4;
            }
            key |= flag << (i * 4);
        }
    }

    /// Percentage (0-100) of reachable, non-finish tiles whose state hash is
    /// shared with a tile requiring a different optimal move.
    function aliasPct(bytes memory tiles, uint8 w_, uint8 h_) internal pure returns (uint256) {
        uint256 w = w_; uint256 h = h_; uint256 n = w * h;

        // multi-source BFS from the finish tiles (same as TrackManager)
        uint16[] memory dist = new uint16[](n);
        uint16[] memory q = new uint16[](n);
        uint256 head; uint256 tail;
        for (uint256 i; i < n; i++) {
            dist[i] = type(uint16).max;
            if (TileTable.isFinish(uint8(tiles[i]))) { dist[i] = 0; q[tail++] = uint16(i); }
        }
        while (head < tail) {
            uint256 cur = q[head++];
            uint256 cx = cur % w; uint256 cy = cur / w;
            uint16 nd = dist[cur] + 1;
            for (uint256 k; k < 4; k++) {
                int256 nx = int256(cx); int256 ny = int256(cy);
                if (k == 0) ny--; else if (k == 1) ny++; else if (k == 2) nx--; else nx++;
                if (nx < 0 || ny < 0 || uint256(nx) >= w || uint256(ny) >= h) continue;
                uint256 ni = uint256(ny) * w + uint256(nx);
                if (TileTable.isWall(uint8(tiles[ni])) || dist[ni] != type(uint16).max) continue;
                dist[ni] = nd;
                q[tail++] = uint16(ni);
            }
        }

        // (hash, optimal-move SET) for every reachable non-finish tile. The
        // set is the 4-bit mask of every direction that strictly decreases BFS
        // distance — i.e. ALL equally-optimal moves, not just the first one. A
        // near-equal fork (two alternate lines within par, H3) yields a cell
        // with several optimal moves; recording only ONE arbitrarily-first move
        // made such a cell look like it conflicted with its symmetric twin even
        // though both cells share a viable action. That over-count is why
        // QUADSTART's two-equal-route NE arm scored aliasPct 31 (>25) despite
        // being measured-learnable. Action-COMPATIBILITY (research/
        // track-authoring-rules.md H1 note) is the right predicate: two aliased
        // cells only defeat a memoryless policy when their optimal-move sets are
        // DISJOINT (no single action is right at both).
        uint32[] memory hashes = new uint32[](n);
        uint8[] memory optMask = new uint8[](n);
        uint256 m;
        for (uint256 i; i < n; i++) {
            if (TileTable.isWall(uint8(tiles[i]))) continue;
            if (TileTable.isFinish(uint8(tiles[i]))) continue;
            if (dist[i] == type(uint16).max) continue;
            uint256 cx = i % w; uint256 cy = i / w;
            // first pass: min neighbour distance; second: mark every dir hitting it
            uint16 bd = dist[i];
            for (uint256 k; k < 4; k++) {
                int256 nx = int256(cx); int256 ny = int256(cy);
                if (k == 0) ny--; else if (k == 1) ny++; else if (k == 2) nx--; else nx++;
                if (nx < 0 || ny < 0 || uint256(nx) >= w || uint256(ny) >= h) continue;
                uint256 ni = uint256(ny) * w + uint256(nx);
                if (TileTable.isWall(uint8(tiles[ni]))) continue;
                if (dist[ni] < bd) bd = dist[ni];
            }
            if (bd >= dist[i]) continue; // no progress move (dead cell); skip
            uint8 mask;
            for (uint256 k; k < 4; k++) {
                int256 nx = int256(cx); int256 ny = int256(cy);
                if (k == 0) ny--; else if (k == 1) ny++; else if (k == 2) nx--; else nx++;
                if (nx < 0 || ny < 0 || uint256(nx) >= w || uint256(ny) >= h) continue;
                uint256 ni = uint256(ny) * w + uint256(nx);
                if (TileTable.isWall(uint8(tiles[ni]))) continue;
                if (dist[ni] == bd) mask |= uint8(1 << k);
            }
            hashes[m] = stateHash(tiles, w, h, cx, cy);
            optMask[m] = mask;
            m++;
        }
        if (m == 0) return 100;

        uint256 conflicted;
        for (uint256 i; i < m; i++) {
            for (uint256 j; j < m; j++) {
                if (i == j) continue;
                // same observation, but no common optimal action -> unlearnable
                if (hashes[i] == hashes[j] && (optMask[i] & optMask[j]) == 0) { conflicted++; break; }
            }
        }
        return conflicted * 100 / m;
    }
}
