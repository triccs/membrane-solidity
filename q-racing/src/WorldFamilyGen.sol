// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FlowTracks} from "../script/FlowTracks.sol";

/// @title WorldFamilyGen — a FAMILY-DRAW daily track in the world's own family
/// @notice research/dailies-difficulty.md §1.4 / §5 (2026-09-30). The generic
///         daily maze (WorldMazeGen) is a different state distribution from
///         every campaign curriculum: certified NN buds finish it 0-14%. A
///         FRESH draw of the world's OWN track generator, seeded by (world, day),
///         measured as a real skill check (W1 lead-ladder family: certified 79%
///         solo / 34% beat the ghost; untrained 35% / 16%). Each family is the
///         world's CURRENT content generator (after the 2026-09-30 probe-gated
///         curriculum), drawn from the roll's uint32 seed:
///
///           1 FLOW      W1: FlowTracks.tiles(KIND_TRIAL) — the W1 Trial family
///                       (lead-in, 3-4 mixed-texture junctions, 1-2 jogs); the
///                       tile guard keeps every Trial / probe draw off the rungs
///                       and so does this family (rungs are J1 / TURNS / J3 / GOO)
///           2 VENTURI   W2 SPEED (2026-10-02): FlowTracks.tiles(KIND_STRIAL) —
///                       the W2 Trial family (lead-in, 3-4 junctions incl. a
///                       boost-lane and a fast-vs-goo junction, 1-2 jogs; ~3,000
///                       layouts). Was WorldBuilder.venturiTiles (the retired
///                       one-lesson venturi ring; venturiTiles is kept below).
///           3 HURDLE    W3: FlowTracks.tiles(KIND_HTRIAL2) (lead-in, an EAST
///                       and a DOWN hurdle segment — the W3 v2 Trial family,
///                       ~1,050 layouts; was KIND_HTRIAL, 18 layouts)
///           4 CRATE     W4: FlowTracks.tiles(KIND_CTRIAL2) (lead-in, an EAST
///                       and a DOWN crate segment, every crate spans the route —
///                       the W4 v2 Trial family, ~1,500 layouts; was KIND_CTRIAL,
///                       36 layouts, whose fast-lane crate could be driven around)
///           5 DELIVERY  W5: a LANE LADDER (laneLadder) of 2-3 item -> deposit
///                       pairs, one per necked stride, each on the fast or slow
///                       lane head (the W5 rungs + Trial are members)
///           6 FARM      W6: the farm field idiom — top corridor with the two
///                       starts and the finish anchor, two dead-end plot lanes
///                       (left column 1-3, right column 7-9, depth 3-5 each)
///
///         Families 1-4 call the campaign painters themselves (FlowTracks is a
///         pure library; venturiTiles is ported byte-for-byte); 5-6 are this
///         library's. The roller (WorldDailyMaze) still gates every draw with
///         ClassMaze.analyze (solvable by addTrack's own BFS). The demo mirror is
///         demo/engine.js ENGINE.worldMaze (checked by test/demo-parity.js).
library WorldFamilyGen {
    uint8 internal constant FAM_FLOW = 1;
    uint8 internal constant FAM_VENTURI = 2;
    uint8 internal constant FAM_HURDLE = 3;
    uint8 internal constant FAM_CRATE = 4;
    uint8 internal constant FAM_DELIVERY = 5;
    uint8 internal constant FAM_FARM = 6;
    uint8 internal constant FAM_MAX = 6;

    uint8 private constant ROAD = 0x10;
    uint8 private constant WALL = 0x11; // venturi / W5 / farm wall
    uint8 private constant GOO = 0x12;
    uint8 private constant FIN = 0x14;
    uint8 private constant START = 0x18;
    uint8 private constant FAST = 0x20;
    uint8 private constant ITEM = 0x90;
    uint8 private constant DEPOT = 0xA0;
    uint8 private constant PLOT = 0xD0;

    /// The day's family track for `seed` (ok = false: unknown family).
    /// PUBLIC (a linked library call, like CurriculumLib): the 2026-10-02 W2-W4
    /// families' FlowTracks programs pushed WorldDailyMaze to 26,843 B when
    /// inlined (EIP-170 24,576); forge links the library on deploy.
    function generate(uint8 family, uint32 seed) public pure returns (bytes memory t, uint8 w, uint8 h, bool ok) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("wfam", family, seed)));
        if (family == FAM_FLOW) (w, h, t) = FlowTracks.tiles(FlowTracks.KIND_TRIAL, rnd);
        else if (family == FAM_VENTURI) (w, h, t) = FlowTracks.tiles(FlowTracks.KIND_STRIAL, rnd);
        else if (family == FAM_HURDLE) (w, h, t) = FlowTracks.tiles(FlowTracks.KIND_HTRIAL2, rnd);
        else if (family == FAM_CRATE) (w, h, t) = FlowTracks.tiles(FlowTracks.KIND_CTRIAL2, rnd);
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

    /// WorldBuilder.venturiTiles, byte for byte: the 13x13 venturi ring, west
    /// goo lane x 2, east goo on x 10 rows 2 + k for every set bit k of the
    /// 9-bit `gooMask`, start (1, sy), finish (11, 6).
    function venturiTiles(uint16 gooMask, uint8 sy) internal pure returns (bytes memory t) {
        t = _fill(169, WALL);
        for (uint256 x = 1; x <= 11; x++) {
            _set(t, 13, x, 1, ROAD);
            _set(t, 13, x, 11, ROAD);
        }
        for (uint256 y = 1; y <= 11; y++) {
            _set(t, 13, 1, y, ROAD);
            _set(t, 13, 11, y, ROAD);
        }
        for (uint256 y = 2; y <= 10; y++) _set(t, 13, 2, y, GOO);
        for (uint256 k; k < 9; k++) if ((gooMask >> k) & 1 == 1) _set(t, 13, 10, 2 + k, GOO);
        _set(t, 13, 1, sy, START);
        _set(t, 13, 11, 6, FIN);
    }

    /// A random W5 lane ladder: 2-3 item -> deposit pairs, one stride each,
    /// stride 5 or 7, fast side and content side (fast / slow lane) per stride
    /// from rnd.
    function _delivery(uint256 rnd) private pure returns (bytes memory t, uint8 w_, uint8 h_) {
        uint256 n = 2 * (2 + (rnd >> 216) % 2);
        uint8[] memory S = new uint8[](n);
        bytes memory content = new bytes(n);
        for (uint256 j; j < n; j++) {
            S[j] = uint8(5 + 2 * ((rnd >> (j * 4)) % 2));
            content[j] = bytes1(j % 2 == 0 ? ITEM : DEPOT);
        }
        return laneLadder(S, rnd >> 100, content, rnd >> 140);
    }

    /// W5 LANE LADDER (2026-09-30, research/dailies-difficulty.md §5 — the
    /// Delivery world's NN-learnable family). A W1 speed ladder (7 wide, WALL
    /// 0x11) whose strides are separated by a one-cell NECK, so every stride
    /// top is a pure choice point: at centre (3,R) both lane heads (2,R) / (4,R)
    /// are in sense range and straight down is wall. Stride j: lanes x = 2 / 4,
    /// rows R..R+S-2, the FAST lane (0x20) on the left iff bit j of
    /// `fastLeftBits`; `content[j]` (0 / ITEM 0x90 / DEPOT 0xA0) replaces the
    /// head of the fast lane iff bit j of `onFastBits`, else the slow lane's;
    /// merge row R+S-1 (x 2..4), neck (3, R+S). Start (3,1), finish anchor
    /// below the last neck. The carry route sense lights only the relevant
    /// lane head (an item when empty-handed, a deposit while holding), so
    /// "take the lit lane, not the fast lane" IS the carry skill; the fast lane
    /// is the ladder habit it must override. (The first W5 corridors put
    /// forks beside an open centre line: measured 0-1 of 12 NN buds certified
    /// in 2400 races — a down-driver never meets a pure side choice.)
    function laneLadder(uint8[] memory S, uint256 fastLeftBits, bytes memory content, uint256 onFastBits)
        internal
        pure
        returns (bytes memory t, uint8 w_, uint8 h_)
    {
        uint256 h = 4;
        for (uint256 j; j < S.length; j++) h += uint256(S[j]) + 1;
        t = _fill(7 * h, WALL);
        _set(t, 7, 3, 1, START);
        uint256 R = 2;
        for (uint256 j; j < S.length; j++) {
            uint256 s = S[j];
            _set(t, 7, 3, R, ROAD);
            (uint256 fx, uint256 sx) = (fastLeftBits >> j) & 1 == 1 ? (2, 4) : (4, 2);
            for (uint256 y = R; y <= R + s - 2; y++) {
                _set(t, 7, fx, y, FAST);
                _set(t, 7, sx, y, ROAD);
            }
            uint8 c = uint8(content[j]);
            if (c != 0) _set(t, 7, (onFastBits >> j) & 1 == 1 ? fx : sx, R, c);
            _set(t, 7, 2, R + s - 1, ROAD);
            _set(t, 7, 3, R + s - 1, ROAD);
            _set(t, 7, 4, R + s - 1, ROAD);
            R += s;
            _set(t, 7, 3, R, ROAD); // neck
            R += 1;
        }
        _set(t, 7, 3, R, FIN);
        (w_, h_) = (7, uint8(h));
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
