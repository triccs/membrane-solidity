// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title WorldFamilyGen — a FAMILY-DRAW daily track in the world's own family
/// @notice research/dailies-difficulty.md §1.4 / §5 (2026-09-30). The generic
///         daily maze (WorldMazeGen) is a different state distribution from
///         every campaign curriculum: certified NN buds finish it 0-14%. A
///         FRESH draw of the world's OWN track generator, seeded by (world, day),
///         measured as a real skill check (W1: certified 79% solo / 34% beat
///         the ghost; untrained 35% / 16%). This library is the pure tile-bytes
///         port of the campaign painters (script/WorldBuilder.sol,
///         script/ContentBuilder.sol), drawn from a uint32 seed instead of an
///         8-bit salt, so a day's track is (almost) never a registered rung:
///
///           1 LADDER    W1: WorldBuilder.buildLeadLadder(nJ 6..8, L 4) — the
///                       W1 Trial's family (lead-in corridor + speed ladder)
///           2 VENTURI   W2: WorldBuilder._buildVenturi WIDENED — ring 11/13/15
///                       wide x 11/13/15 tall, west goo lane full / top / bottom,
///                       east goo half top / bottom, start row and finish row
///                       each one of three, optional left-right mirror (972
///                       shapes; the original generator had 6 and W2's rungs +
///                       Trial already use that family)
///           3 HURDLE    W3: WorldBuilder._buildHurdleLadder(nJ 6..8)
///           4 CRATE     W4: _buildCrateLadder or _buildCrateWall (nJ 6..8)
///           5 DELIVERY  W5: a porter corridor of 2-3 item -> deposit pairs, each
///                       item / deposit either ON the line or in a side lane of
///                       a fork (the R0 / R2 / Trial idioms), 1-2 road gaps
///           6 FARM      W6: the farm field idiom — top corridor with the two
///                       starts and the finish anchor, two dead-end plot lanes
///                       (left column 1-3, right column 7-9, depth 3-5 each)
///
///         Every painter byte-matches its script counterpart for the same
///         strides / sides (the family's rungs are members of the family). The
///         roller (WorldDailyMaze) still gates every draw with ClassMaze.analyze
///         (solvable by addTrack's own BFS). The demo mirror is
///         demo/engine.js ENGINE.worldMaze (checked by test/demo-parity.js).
library WorldFamilyGen {
    uint8 internal constant FAM_LADDER = 1;
    uint8 internal constant FAM_VENTURI = 2;
    uint8 internal constant FAM_HURDLE = 3;
    uint8 internal constant FAM_CRATE = 4;
    uint8 internal constant FAM_DELIVERY = 5;
    uint8 internal constant FAM_FARM = 6;
    uint8 internal constant FAM_MAX = 6;

    // ladder-family bytes (WorldBuilder._paint*)
    uint8 private constant L_WALL = 0x01;
    uint8 private constant ROAD = 0x10;
    uint8 private constant WALL = 0x11; // venturi / W5 / farm wall
    uint8 private constant GOO = 0x12;
    uint8 private constant FIN = 0x14;
    uint8 private constant START = 0x18;
    uint8 private constant FAST = 0x20;
    uint8 private constant ITEM = 0x90;
    uint8 private constant DEPOT = 0xA0;
    uint8 private constant PLOT = 0xD0;
    uint8 private constant HURDLE = 0xE0;
    uint8 private constant CRATE = 0xF0;

    // ladder mid-stride content
    uint8 private constant MID_NONE = 0;
    uint8 private constant MID_HURDLE = 1;
    uint8 private constant MID_CRATE = 2;
    uint8 private constant MID_WALL = 3;

    /// The day's family track for `seed` (ok = false: unknown family).
    function generate(uint8 family, uint32 seed) internal pure returns (bytes memory t, uint8 w, uint8 h, bool ok) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("wfam", family, seed)));
        uint256 nJ = 6 + (rnd >> 200) % 3;
        if (family == FAM_LADDER) (t, w, h) = _ladder(rnd, nJ, MID_NONE, true);
        else if (family == FAM_VENTURI) (t, w, h) = _venturi(rnd);
        else if (family == FAM_HURDLE) (t, w, h) = _ladder(rnd, nJ, MID_HURDLE, false);
        else if (family == FAM_CRATE) (t, w, h) = _ladder(rnd, nJ, (rnd >> 208) & 1 == 1 ? MID_WALL : MID_CRATE, false);
        else if (family == FAM_DELIVERY) (t, w, h) = _delivery(rnd);
        else if (family == FAM_FARM) (t, w, h) = _farm(rnd);
        else return (t, 0, 0, false);
        ok = true;
    }

    function _set(bytes memory t, uint256 w, uint256 x, uint256 y, uint8 b) private pure {
        t[y * w + x] = bytes1(b);
    }

    function _fill(uint256 n, uint8 b) private pure returns (bytes memory t) {
        t = new bytes(n);
        for (uint256 i; i < n; i++) t[i] = bytes1(b);
    }

    /// The speed ladder (strides 5/7/9 from rnd nibbles, fast side from rnd bit
    /// 100 + j) — WorldBuilder._paint / _paintHurdle / _paintCrate / _paintWall
    /// (centre column 3, start above row 2) or, `lead`, buildLeadLadder with
    /// L = 4 (goo + start at the west end of a row-1 corridor dropping into the
    /// ladder's top; centre column 5, body from row 3).
    function _ladder(uint256 rnd, uint256 nJ, uint8 mid, bool lead)
        private
        pure
        returns (bytes memory t, uint8 w_, uint8 h_)
    {
        uint256 hSum = lead ? 5 : 4;
        uint256[] memory strides = new uint256[](nJ);
        for (uint256 j; j < nJ; j++) {
            strides[j] = 5 + 2 * ((rnd >> (j * 4)) % 3);
            hSum += strides[j];
        }
        uint256 w = lead ? 9 : 7;
        uint256 c = lead ? 5 : 3;
        t = _fill(w * hSum, L_WALL);
        uint256 R;
        if (lead) {
            _set(t, w, 1, 1, GOO);
            _set(t, w, 2, 1, START);
            for (uint256 x = 3; x <= 5; x++) _set(t, w, x, 1, ROAD);
            _set(t, w, 5, 2, ROAD);
            R = 3;
        } else {
            _set(t, w, 3, 1, START);
            R = 2;
        }
        for (uint256 j; j < nJ; j++) {
            uint256 S = strides[j];
            _set(t, w, c, R, ROAD);
            (uint256 fx, uint256 sx) = (rnd >> (100 + j)) & 1 == 1 ? (c - 1, c + 1) : (c + 1, c - 1);
            for (uint256 y = R; y <= R + S - 2; y++) {
                _set(t, w, fx, y, FAST);
                _set(t, w, sx, y, ROAD);
            }
            uint256 m = R + S / 2;
            if (mid == MID_HURDLE || mid == MID_WALL) {
                uint8 b = mid == MID_HURDLE ? HURDLE : CRATE;
                _set(t, w, c - 1, m, b);
                _set(t, w, c, m, b);
                _set(t, w, c + 1, m, b);
            } else if (mid == MID_CRATE) {
                _set(t, w, fx, m, CRATE);
            }
            _set(t, w, c - 1, R + S - 1, ROAD);
            _set(t, w, c + 1, R + S - 1, ROAD);
            _set(t, w, c, R + S - 1, ROAD);
            R += S;
        }
        _set(t, w, c, R, FIN);
        (w_, h_) = (uint8(w), uint8(hSum));
    }

    /// WIDENED venturi ring. With W = H = 13, west lane full, finish row cy and
    /// no mirror this is WorldBuilder._buildVenturi byte for byte (rnd bit 0 =
    /// east goo half, bits 1.. = start row).
    function _venturi(uint256 rnd) private pure returns (bytes memory t, uint8 w_, uint8 h_) {
        uint256 W = 11 + 2 * ((rnd >> 216) % 3);
        uint256 H = 11 + 2 * ((rnd >> 224) % 3);
        uint256 cy = H / 2;
        bool mirror = (rnd >> 248) & 1 == 1;
        t = _fill(W * H, WALL);
        for (uint256 x = 1; x <= W - 2; x++) {
            _vset(t, W, x, 1, ROAD, mirror);
            _vset(t, W, x, H - 2, ROAD, mirror);
        }
        for (uint256 y = 1; y <= H - 2; y++) {
            _vset(t, W, 1, y, ROAD, mirror);
            _vset(t, W, W - 2, y, ROAD, mirror);
        }
        // west inner goo lane (x = 2): full / top half / bottom half
        uint256 wm = (rnd >> 232) % 3;
        (uint256 g0, uint256 g1) = wm == 0 ? (2, H - 3) : wm == 1 ? (2, cy) : (cy, H - 3);
        for (uint256 y = g0; y <= g1; y++) _vset(t, W, 2, y, GOO, mirror);
        // east inner goo descent on ONE half (x = W - 3)
        (uint256 e0, uint256 e1) = (rnd & 1) == 1 ? (2, cy - 1) : (cy + 1, H - 3);
        for (uint256 y = e0; y <= e1; y++) _vset(t, W, W - 3, y, GOO, mirror);
        _vset(t, W, 1, cy - 1 + (rnd >> 1) % 3, START, mirror);
        _vset(t, W, W - 2, cy - 1 + ((rnd >> 240) % 3 + 1) % 3, FIN, mirror);
        (w_, h_) = (uint8(W), uint8(H));
    }

    function _vset(bytes memory t, uint256 w, uint256 x, uint256 y, uint8 b, bool mirror) private pure {
        _set(t, w, mirror ? w - 1 - x : x, y, b);
    }

    /// W5 porter corridor (7 wide, WALL 0x11): start (3,1), road (3,2), then
    /// 2-3 pairs of [item segment, 1-2 road gap, deposit segment, 1 road gap];
    /// a segment is ON the line (centre cell) or a FORK (a 3-open row with the
    /// tile in the left or right lane, then a 3-open merge row — _buildW5R2's
    /// idiom). Finish anchor below the last gap (noFinish under EVENT_COUNT).
    function _delivery(uint256 rnd) private pure returns (bytes memory t, uint8 w_, uint8 h_) {
        uint256 pairs = 2 + (rnd >> 216) % 2;
        uint256 w = 7;
        uint256 rows = 4; // wall, start, road ... finish, wall
        for (uint256 k; k < pairs; k++) {
            uint256 b = rnd >> (100 + k * 8);
            rows += (b & 1 == 1 ? 2 : 1) + 1 + (b >> 1) % 2 + ((b >> 2) & 1 == 1 ? 2 : 1) + 1;
        }
        t = _fill(w * rows, WALL);
        _set(t, w, 3, 1, START);
        _set(t, w, 3, 2, ROAD);
        uint256 y = 3;
        for (uint256 k; k < pairs; k++) {
            uint256 b = rnd >> (100 + k * 8);
            y = _seg(t, y, b & 1 == 1, (b >> 3) & 1 == 1, ITEM);
            for (uint256 g; g < 1 + (b >> 1) % 2; g++) _set(t, w, 3, y++, ROAD);
            y = _seg(t, y, (b >> 2) & 1 == 1, (b >> 4) & 1 == 1, DEPOT);
            _set(t, w, 3, y++, ROAD);
        }
        _set(t, w, 3, y, FIN);
        (w_, h_) = (uint8(w), uint8(rows));
    }

    function _seg(bytes memory t, uint256 y, bool fork, bool left, uint8 b) private pure returns (uint256) {
        if (!fork) {
            _set(t, 7, 3, y, b);
            return y + 1;
        }
        _set(t, 7, 2, y, left ? b : ROAD);
        _set(t, 7, 3, y, ROAD);
        _set(t, 7, 4, y, left ? ROAD : b);
        _set(t, 7, 2, y + 1, ROAD);
        _set(t, 7, 3, y + 1, ROAD);
        _set(t, 7, 4, y + 1, ROAD);
        return y + 2;
    }

    /// W6 farm field (11 wide, WALL 0x11): row 1 "#...SFS...#" (starts x 4 / 6,
    /// finish anchor x 5), two dead-end plot lanes hanging off it — left lane
    /// column 1-3, right lane column 7-9, each 3-5 plots deep. ContentBuilder's
    /// field (lanes 2 / 8, depth 5) and Trial (1 / 9, depth 5) are members.
    function _farm(uint256 rnd) private pure returns (bytes memory t, uint8 w_, uint8 h_) {
        uint256 w = 11;
        uint256 xl = 1 + (rnd >> 216) % 3;
        uint256 xr = 7 + (rnd >> 224) % 3;
        uint256 dl = 3 + (rnd >> 232) % 3;
        uint256 dr = 3 + (rnd >> 240) % 3;
        uint256 h = 3 + (dl > dr ? dl : dr);
        t = _fill(w * h, WALL);
        for (uint256 x = 1; x <= 9; x++) _set(t, w, x, 1, ROAD);
        _set(t, w, 4, 1, START);
        _set(t, w, 5, 1, FIN);
        _set(t, w, 6, 1, START);
        for (uint256 y = 2; y < 2 + dl; y++) _set(t, w, xl, y, PLOT);
        for (uint256 y = 2; y < 2 + dr; y++) _set(t, w, xr, y, PLOT);
        (w_, h_) = (uint8(w), uint8(h));
    }
}
