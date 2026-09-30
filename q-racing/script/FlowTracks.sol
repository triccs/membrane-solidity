// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TrackManager} from "../src/TrackManager.sol";

/// @title FlowTracks — the W1 "flow" track FAMILY generator (research/campaign-trials.md §3)
/// @notice World 1's content after the 2026-09-30 probe-gated curriculum ruling.
///         Every track FLOWS down and east — the one convention a LOCAL-observation
///         brain can hold consistently (stateHash/nnObserve see only the four
///         cells one speed-step away, no coordinates): ROOKIE's up-going corridors
///         and the venturi ring alias ladder lanes with the OPPOSITE optimal action
///         (MEASURED: the best single local policy over ROOKIE + the ladders DNFs
///         ROOKIE), so they cannot share one brain. Within the flow family the
///         oracle local policy is within 1.04x of optimal on every draw.
///
///         A draw is a PROGRAM read off a keccak bit-stream
///         r = keccak256(abi.encodePacked("w1flow.", kind, uint256 seed)),
///         take(n) = r % n, r /= n:
///           lead L   : L == 0 -> start (3,1) straight above the first block;
///                      L > 0  -> goo (1,1) behind the start (2,1), road east to
///                      the corner (L+1,1), a one-cell drop below it.
///           J s f t  : a junction block below the cursor (stride s in {5,7,9}, fast
///                      lane on the west when f == 1, texture t: 0 = speed-2 fast
///                      lane vs road, 1 = road vs goo) — the classic ladder block.
///           jog k    : two cells down to a corner, then k cells east.
///           run d    : d cells straight down (a 1-cell spacer between blocks).
///         Families (KIND_*): TURNS (corridors + corners, no junctions), J1 (one
///         speed junction), J3 (three), GOO (2-3 goo junctions), TRIAL (lead-in,
///         3-4 mixed-texture junctions, 1-2 jogs) — the Trial composes every
///         rung's lesson and nothing else (every observation on a Trial draw's
///         optimal line occurs on some rung-family draw, MEASURED).
///
/// The Python twin (research harness) is byte-identical: test/FlowTracks.t.sol
/// pins tile hashes of fixed draws.
library FlowTracks {
    uint8 internal constant KIND_TURNS = 0;
    uint8 internal constant KIND_J1 = 1;
    uint8 internal constant KIND_J3 = 2;
    uint8 internal constant KIND_GOO = 3;
    uint8 internal constant KIND_TRIAL = 4;
    // VERB families (W3 Jumping / W4 Shooting, research/campaign-trials.md §6):
    // the same flow junction blocks with the verb obstacle mid-stride — tex 2 a
    // full hurdle row across a road-vs-goo junction (JUMP to cross; a speed-2
    // lane would either skip the row or dead-end on it, and a symmetric
    // road/road fork is an observation no W1 driver has seen — MEASURED: it
    // stalls the frozen movement heads), tex 3 a crate in the FAST lane, tex 4
    // a full crate row. Verb Trials are SHORT (a lead-in + ONE verb junction):
    // a kind-3 race costs ~125-150k gas a tick (MEASURED on chain).
    uint8 internal constant KIND_HJ1 = 5; // one hurdle junction
    uint8 internal constant KIND_HJ2 = 6; // two hurdle junctions
    uint8 internal constant KIND_HTRIAL = 7; // lead-in + one hurdle junction
    uint8 internal constant KIND_CJ1 = 8; // one fast-lane crate junction
    uint8 internal constant KIND_CW = 9; // two crate-wall junctions
    uint8 internal constant KIND_CTRIAL = 10; // lead-in + one crate / crate-wall junction

    uint8 internal constant OP_J = 1;
    uint8 internal constant OP_JOG = 2;
    uint8 internal constant OP_RUN = 3;

    uint8 internal constant WALL = 0x01;
    uint8 internal constant ROAD = 0x10;
    uint8 internal constant FAST = 0x20;
    uint8 internal constant GOO = 0x12;
    uint8 internal constant START = 0x18;
    uint8 internal constant FINISH = 0x14;
    uint8 internal constant HURDLE = 0xE0;
    uint8 internal constant CRATE = 0xF0;

    struct Prog {
        uint8 lead;
        uint8 n;
        uint8[24] op;
        uint8[24] a; // stride / jog k / run d
        uint8[24] b; // fast-west flag
        uint8[24] c; // texture
    }

    function kindName(uint8 kind) internal pure returns (string memory) {
        if (kind == KIND_TURNS) return "turns";
        if (kind == KIND_J1) return "j1";
        if (kind == KIND_J3) return "j3";
        if (kind == KIND_GOO) return "goo";
        if (kind == KIND_TRIAL) return "trial";
        if (kind == KIND_HJ1) return "hj1";
        if (kind == KIND_HJ2) return "hj2";
        if (kind == KIND_HTRIAL) return "htrial";
        if (kind == KIND_CJ1) return "cj1";
        if (kind == KIND_CW) return "cw";
        return "ctrial";
    }

    function _push(Prog memory p, uint8 op, uint8 a, uint8 b, uint8 c) private pure {
        p.op[p.n] = op;
        p.a[p.n] = a;
        p.b[p.n] = b;
        p.c[p.n] = c;
        p.n++;
    }

    /// The draw's program (see the header). Mirrors flow.py program() exactly,
    /// including the ORDER of takes: per junction tex (TRIAL only), stride, side.
    function program(uint8 kind, uint256 seed) internal pure returns (Prog memory p) {
        uint256 r = uint256(keccak256(abi.encodePacked("w1flow.", kindName(kind), seed)));
        if (kind == KIND_TURNS) {
            p.lead = uint8(2 + r % 5);
            r /= 5;
            uint256 m = 2 + r % 2;
            r /= 2;
            for (uint256 i; i < m; i++) {
                _push(p, OP_RUN, uint8(2 + r % 4), 0, 0);
                r /= 4;
                _push(p, OP_JOG, uint8(2 + r % 4), 0, 0);
                r /= 4;
            }
            return p;
        }
        uint256 nJ;
        uint256 jm;
        uint256 vm; // verb Trials: which of the two junctions carry the verb
        if (kind == KIND_TRIAL) {
            p.lead = uint8(2 + r % 5);
            r /= 5;
            nJ = 3 + r % 2; // 3-4 junctions: a pooled Trial (8 races) stays under ~20M gas
            r /= 2;
            uint256 nj = 1 + r % 2;
            r /= 2;
            for (uint256 i; i < nj; i++) {
                jm |= uint256(1) << (1 + r % (nJ - 1));
                r /= (nJ - 1);
            }
        } else if (kind == KIND_HTRIAL || kind == KIND_CTRIAL) {
            p.lead = uint8(2 + r % 3);
            r /= 3;
            nJ = 1;
            vm = 1;
        } else if (kind == KIND_J1 || kind == KIND_HJ1 || kind == KIND_CJ1) {
            nJ = 1;
        } else if (kind == KIND_J3) {
            nJ = 3;
        } else if (kind == KIND_CW || kind == KIND_HJ2) {
            nJ = 2;
        } else {
            nJ = 2 + r % 2;
            r /= 2;
        }
        for (uint256 j; j < nJ; j++) {
            if ((jm >> j) & 1 == 1) {
                _push(p, OP_JOG, uint8(2 + r % 4), 0, 0);
                r /= 4;
                _push(p, OP_RUN, 1, 0, 0);
            } else if (j > 0) {
                _push(p, OP_RUN, 1, 0, 0);
            }
            uint8 tex;
            if (kind == KIND_TRIAL) {
                tex = uint8(r % 2);
                r /= 2;
            } else if (kind == KIND_GOO) {
                tex = 1;
            } else if (kind == KIND_HJ1 || kind == KIND_HJ2) {
                tex = 2;
            } else if (kind == KIND_CJ1) {
                tex = 3;
            } else if (kind == KIND_CW) {
                tex = 4;
            } else if (kind == KIND_HTRIAL) {
                if ((vm >> j) & 1 == 1) tex = 2;
            } else if (kind == KIND_CTRIAL) {
                if ((vm >> j) & 1 == 1) {
                    tex = uint8(3 + r % 2); // a fast-lane crate or a crate wall
                    r /= 2;
                }
            }
            uint8 s = uint8(5 + 2 * (r % 3));
            r /= 3;
            uint8 f = uint8(r % 2);
            r /= 2;
            _push(p, OP_J, s, f, tex);
        }
    }

    /// Extent pass: final cursor row and the widest column the paint touches.
    function _extent(Prog memory p) private pure returns (uint256 maxX, uint256 y) {
        uint256 c;
        if (p.lead == 0) {
            (c, y, maxX) = (3, 1, 3);
        } else {
            c = uint256(p.lead) + 1;
            (y, maxX) = (2, c);
        }
        for (uint256 i; i < p.n; i++) {
            uint8 op = p.op[i];
            if (op == OP_J) {
                y = y + p.a[i];
                if (c + 1 > maxX) maxX = c + 1;
            } else if (op == OP_JOG) {
                c += p.a[i];
                y += 2;
                if (c > maxX) maxX = c;
            } else {
                y += p.a[i];
            }
        }
    }

    function _set(bytes memory t, uint256 w, uint256 x, uint256 y, uint8 b) private pure {
        t[y * w + x] = bytes1(b);
    }

    /// Paint a program (flow.py paint(), same write order).
    function paint(Prog memory p) internal pure returns (uint8 w, uint8 h, bytes memory t) {
        (uint256 maxX, uint256 yEnd) = _extent(p);
        uint256 W = maxX + 3;
        uint256 H = yEnd + 3;
        t = new bytes(W * H);
        for (uint256 i; i < t.length; i++) t[i] = bytes1(WALL);
        uint256 c;
        uint256 y;
        if (p.lead == 0) {
            (c, y) = (3, 1);
            _set(t, W, 3, 1, START);
        } else {
            _set(t, W, 1, 1, GOO);
            _set(t, W, 2, 1, START);
            for (uint256 x = 3; x <= uint256(p.lead) + 1; x++) _set(t, W, x, 1, ROAD);
            c = uint256(p.lead) + 1;
            _set(t, W, c, 2, ROAD);
            y = 2;
        }
        for (uint256 i; i < p.n; i++) {
            uint8 op = p.op[i];
            if (op == OP_J) {
                (uint8 fast, uint8 slow) = p.c[i] == 1 || p.c[i] == 2 ? (ROAD, GOO) : (FAST, ROAD);
                uint256 S = p.a[i];
                uint256 R = y + 1;
                _set(t, W, c, R, ROAD);
                (uint256 fx, uint256 sx) = p.b[i] == 1 ? (c - 1, c + 1) : (c + 1, c - 1);
                for (uint256 rr = R; rr < R + S - 1; rr++) {
                    _set(t, W, fx, rr, fast);
                    _set(t, W, sx, rr, slow);
                }
                uint256 mid = R + S / 2;
                if (p.c[i] == 2 || p.c[i] == 4) {
                    uint8 ob = p.c[i] == 2 ? HURDLE : CRATE;
                    _set(t, W, c - 1, mid, ob);
                    _set(t, W, c, mid, ob);
                    _set(t, W, c + 1, mid, ob);
                } else if (p.c[i] == 3) {
                    _set(t, W, fx, mid, CRATE);
                }
                _set(t, W, c - 1, R + S - 1, ROAD);
                _set(t, W, c, R + S - 1, ROAD);
                _set(t, W, c + 1, R + S - 1, ROAD);
                y = R + S - 1;
            } else if (op == OP_JOG) {
                uint256 k = p.a[i];
                _set(t, W, c, y + 1, ROAD);
                for (uint256 x = c; x <= c + k; x++) _set(t, W, x, y + 2, ROAD);
                c += k;
                y += 2;
            } else {
                for (uint256 d = 1; d <= p.a[i]; d++) _set(t, W, c, y + d, ROAD);
                y += p.a[i];
            }
        }
        _set(t, W, c, y + 1, FINISH);
        return (uint8(W), uint8(H), t);
    }

    function tiles(uint8 kind, uint256 seed) internal pure returns (uint8 w, uint8 h, bytes memory t) {
        return paint(program(kind, seed));
    }

    function add(TrackManager tm, uint8 kind, uint256 seed) internal returns (uint256 id) {
        (uint8 w, uint8 h, bytes memory t) = paint(program(kind, seed));
        id = tm.addTrack(w, h, t);
    }

    /// keccak256(w, h, tiles) — CurriculumLib.tileHash's identity.
    function hashOf(uint8 w, uint8 h, bytes memory t) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(w, h, t));
    }

    /// A probe / Trial POOL: up to `n` draws scanning seed0, seed0+1, ... (at
    /// most `scan` seeds), keeping only DISTINCT tiles none of which equals an
    /// `exclude` hash (the trained rungs) — flow.py pool(). A family with fewer
    /// distinct layouts returns fewer (J1 has six).
    function distinctPool(
        TrackManager tm,
        uint8 kind,
        uint256 seed0,
        uint256 n,
        bytes32[] memory exclude,
        uint256 scan
    ) internal returns (uint256[] memory ids) {
        ids = new uint256[](n);
        bytes32[] memory seen = new bytes32[](n);
        uint256 got;
        for (uint256 s = seed0; s < seed0 + scan && got < n; s++) {
            (uint8 w, uint8 h, bytes memory t) = paint(program(kind, s));
            bytes32 hsh = hashOf(w, h, t);
            bool dup;
            for (uint256 i; i < exclude.length && !dup; i++) dup = exclude[i] == hsh;
            for (uint256 i; i < got && !dup; i++) dup = seen[i] == hsh;
            if (dup) continue;
            seen[got] = hsh;
            ids[got++] = tm.addTrack(w, h, t);
        }
        assembly ("memory-safe") {
            mstore(ids, got)
        }
    }
}
