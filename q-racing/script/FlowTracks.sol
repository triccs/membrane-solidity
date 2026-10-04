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
    // ---- 2026-10-02 (owner rulings: W2 real speed skills, W3/W4 must-use verbs, wider
    // generators; research/campaign-trials.md §16-§17). Same keccak program stream and
    // painter; new junction textures (5 boost/fast, 6 boost/road, 8 fast/goo, 10 a
    // crate row across road/goo lanes) and OBSTACLE CELLS in runs, jogs and the lead-in.
    // W2 SPEED: every draw is a lead-in + flow junctions (+ maybe a jog).
    uint8 internal constant KIND_SBOOST = 11; // 1-2 boost-lane junctions (boost vs fast / boost vs road)
    uint8 internal constant KIND_SSLICK = 12; // 2 fast-vs-goo junctions (odd strides)
    uint8 internal constant KIND_STRIAL = 13; // lead-in, 3-4 junctions: 2 boost (one boost-vs-road 13) + 1 slick, 1-2 jogs
    // W3 JUMP v2 (hurdles span the route: no detour), W4 SHOOT v2 (crates span the route).
    uint8 internal constant KIND_HRUN = 14; // a vertical run with 1-2 hurdles (down jumps)
    uint8 internal constant KIND_HJUNC = 15; // 1-2 segments: hurdle-row junctions / hurdle runs (down)
    uint8 internal constant KIND_HJOG = 16; // lead-in hurdle + a jog with 1-2 hurdles (EAST jumps)
    uint8 internal constant KIND_HTRIAL2 = 17; // lead-in (+hurdle) + an east and a down hurdle segment
    uint8 internal constant KIND_CRUN = 18; // a vertical run with 1-2 crates
    uint8 internal constant KIND_CJUNC = 19; // 1-2 segments: crate-row junctions / crate runs (down shots)
    uint8 internal constant KIND_CJOG = 20; // lead-in crate + a jog with 1-2 crates (EAST shots)
    uint8 internal constant KIND_CTRIAL2 = 21; // lead-in (+crate) + an east and a down crate segment
    // ---- 2026-10-03 (owner ruling: build on each world, pets keep W1; research/campaign-trials.md
    // s23): W5 DELIVERY and W6 FARM on the flow convention. W5: the item / the deposit sits on the
    // HEAD of one lane of a fast/road junction (textures 20-23); the carry route sense lights only the
    // live target, so "take the lit lane" is the skill and every choice is a W1 junction choice.
    // W6: depth-1 PLOT pockets EAST of a down run (OP_RUNE), entered in the flow direction; the only
    // anti-flow move is the exit from a dead end W1 never shows (ripenTicks 1: tend, step out, the
    // plot is ripe and lit, step back in, harvest).
    uint8 internal constant KIND_DSLOW = 22; // lead-in, item on a SLOW lane head, maybe a jog, deposit on a slow lane head
    uint8 internal constant KIND_DLANE = 23; // the same, each head on the fast or slow lane at random
    uint8 internal constant KIND_DTRIAL = 24; // lead-in, an item and a deposit junction (random lanes) + one W1 junction, 1-2 jogs
    uint8 internal constant KIND_FFIELD = 25; // ("fe5") lead-in, a W1 junction, maybe a jog, a run with two east plot pockets
    uint8 internal constant KIND_FTRIAL = 26; // ("ft6") lead-in, W1 junction, east-pocket run, jog, east-pocket run
    // ---- 2026-10-04 (lane ghosts-dailies, research/dailies-difficulty.md §7): the W2 / W5 DAILY
    // families (WorldFamilyGen 2 / 5), measured skill-testing on calibration days and confirmed held-out.
    uint8 internal constant KIND_SDAILY = 27; // the STRIAL program with every 13-stride boost-vs-road lane WEST
    uint8 internal constant KIND_DMIX2 = 28; // lead-in, item / deposit / item / deposit (each pair on opposite lane types), 1-2 jogs

    uint8 internal constant OP_J = 1;
    uint8 internal constant OP_JOG = 2;
    uint8 internal constant OP_RUN = 3;
    uint8 internal constant OP_RUNE = 4; // a run (a = d) with PLOT pockets east of rows b and c (0 = none)

    uint8 internal constant WALL = 0x01;
    uint8 internal constant ROAD = 0x10;
    uint8 internal constant FAST = 0x20;
    uint8 internal constant GOO = 0x12;
    uint8 internal constant START = 0x18;
    uint8 internal constant FINISH = 0x14;
    uint8 internal constant HURDLE = 0xE0;
    uint8 internal constant CRATE = 0xF0;
    uint8 internal constant BOOST = 0x30;
    uint8 internal constant ITEM = 0x90; // TileTable.PICKUP_ITEM
    uint8 internal constant DEPOT = 0xA0; // TileTable.BELT
    uint8 internal constant PLOT = 0xD0; // TileTable PLOT

    struct Prog {
        uint8 lead;
        uint8 n;
        uint8[24] op;
        uint8[24] a; // stride / jog k / run d
        uint8[24] b; // fast-west flag (J) / first obstacle offset (jog j, run i; 0 = none)
        uint8[24] c; // texture (J) / second obstacle offset (jog, run; 0 = none)
        uint8 leadOb; // lead-in obstacle column (0 = none), row 1
        uint8 obByte; // the obstacle tile of this draw (HURDLE / CRATE)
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
        if (kind == KIND_CTRIAL) return "ctrial";
        if (kind == KIND_SBOOST) return "sboost";
        if (kind == KIND_SSLICK) return "sslick";
        if (kind == KIND_STRIAL) return "strial";
        if (kind == KIND_HRUN) return "hrun";
        if (kind == KIND_HJUNC) return "hjunc";
        if (kind == KIND_HJOG) return "hjog";
        if (kind == KIND_HTRIAL2) return "htrial2";
        if (kind == KIND_CRUN) return "crun";
        if (kind == KIND_CJUNC) return "cjunc";
        if (kind == KIND_CJOG) return "cjog";
        if (kind == KIND_CTRIAL2) return "ctrial2";
        if (kind == KIND_DSLOW) return "dslow";
        if (kind == KIND_DLANE) return "dlane";
        if (kind == KIND_DTRIAL) return "dtrial";
        // the W6 families keep their research-harness names (the keccak stream is the format)
        if (kind == KIND_FFIELD) return "fe5";
        if (kind == KIND_SDAILY) return "sdaily";
        if (kind == KIND_DMIX2) return "dmix2";
        return "ft6";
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
        if (kind >= KIND_SBOOST) return _program2(kind, Rng(r));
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

    // ------------------------------------------------ 2026-10-02 families
    /// The keccak bit-stream as a memory cursor (take(n) = r % n, r /= n).
    struct Rng {
        uint256 r;
    }

    function _take(Rng memory g, uint256 n) private pure returns (uint256 v) {
        v = g.r % n;
        g.r /= n;
    }

    /// Boost lanes are 6 or 12 cells (stride 7 / 13): a multiple of both 2 and
    /// 3, so a speed-3 (and a speed-2) car lands exactly on the merge row.
    function _boostStride(Rng memory g) private pure returns (uint8) {
        return _take(g, 2) == 1 ? 13 : 7;
    }

    /// Programs of the 2026-10-02 kinds (twin: the research harness speed.js /
    /// verb.js, hash-pinned by test/FlowTracks.t.sol). The ORDER of takes is
    /// part of the format.
    function _program2(uint8 kind, Rng memory g) private pure returns (Prog memory p) {
        if (kind <= KIND_STRIAL || kind == KIND_SDAILY) return _speedProgram(kind, g);
        if (kind >= KIND_DSLOW) return _workProgram(kind, g);
        bool hurdle = kind <= KIND_HTRIAL2;
        p.obByte = hurdle ? HURDLE : CRATE;
        uint8 fam = hurdle ? kind - KIND_HRUN : kind - KIND_CRUN; // 0 run, 1 junc, 2 jog, 3 trial
        if (fam == 0) {
            _segRun(p, g, hurdle);
        } else if (fam == 1) {
            uint256 n = 1 + _take(g, 2);
            for (uint256 i; i < n; i++) {
                if (i > 0) _push(p, OP_RUN, 1, 0, 0);
                if (_take(g, 2) == 1) _segJunc(p, g, hurdle);
                else _segRun(p, g, hurdle);
            }
        } else if (fam == 2) {
            p.lead = uint8(3 + _take(g, 3));
            p.leadOb = _leadOb(p.lead, g, hurdle);
            _segJog(p, g, hurdle);
            _push(p, OP_RUN, 1, 0, 0);
        } else {
            p.lead = uint8(2 + _take(g, 4));
            if (_take(g, 2) == 1) p.leadOb = _leadOb(p.lead, g, hurdle);
            bool east = p.leadOb == 0 ? true : _take(g, 2) == 1;
            bool downJunc = _take(g, 2) == 1;
            if (east && _take(g, 2) == 1) {
                _segJog(p, g, hurdle);
                _segDown(p, g, hurdle, downJunc);
            } else {
                _segDown(p, g, hurdle, downJunc);
                if (east) {
                    _push(p, OP_RUN, 1, 0, 0);
                    _segJog(p, g, hurdle);
                }
            }
        }
    }

    function _segDown(Prog memory p, Rng memory g, bool hurdle, bool junc) private pure {
        if (junc) _segJunc(p, g, hurdle);
        else _segRun(p, g, hurdle);
    }

    /// A vertical run of 3-5 cells with an obstacle at offset i (hurdle: 1..d-1, the
    /// landing stays on the run; crate: 2..d, met at range >= 2) and maybe a second
    /// one two cells further on.
    function _segRun(Prog memory p, Rng memory g, bool hurdle) private pure {
        uint256 d = 3 + _take(g, 3);
        uint256 i = hurdle ? 1 + _take(g, d - 1) : 2 + _take(g, d - 1);
        uint256 i2;
        if (_take(g, 2) == 1 && i + 2 <= (hurdle ? d - 1 : d)) i2 = i + 2;
        _push(p, OP_RUN, uint8(d), uint8(i), uint8(i2));
    }

    /// A jog of 3-5 cells east with an obstacle at column offset j (hurdle: 2..k-1,
    /// the car is already heading EAST; crate: 2..k), maybe a second at j + 2; then a
    /// 1-cell spacer.
    function _segJog(Prog memory p, Rng memory g, bool hurdle) private pure {
        uint256 k = 3 + _take(g, 3);
        uint256 j = hurdle ? 2 + _take(g, k - 2) : 2 + _take(g, k - 1);
        uint256 j2;
        if (_take(g, 2) == 1 && j + 2 <= (hurdle ? k - 1 : k)) j2 = j + 2;
        _push(p, OP_JOG, uint8(k), uint8(j), uint8(j2));
        _push(p, OP_RUN, 1, 0, 0);
    }

    /// A junction whose full row (both lanes + centre) is the obstacle: hurdle rows
    /// across road/goo lanes (tex 2), crate rows across road/goo lanes (tex 10).
    function _segJunc(Prog memory p, Rng memory g, bool hurdle) private pure {
        uint8 s = uint8(5 + 2 * _take(g, 3));
        uint8 f = uint8(_take(g, 2));
        _push(p, OP_J, s, f, hurdle ? 2 : 10);
    }

    /// The lead-in obstacle column on row 1 (the start is (2,1), heading DOWN):
    /// a hurdle at x in [4, L] (the landing x+1 stays on the corridor), a crate at
    /// x in {4, 5} (met at range 2-3 from the start). 0 = the lead is too short.
    function _leadOb(uint8 lead, Rng memory g, bool hurdle) private pure returns (uint8) {
        if (hurdle) return lead >= 4 ? uint8(4 + _take(g, lead - 3)) : 0;
        return lead >= 3 ? uint8(4 + _take(g, (lead < 4 ? lead : 4) - 2)) : 0;
    }

    /// W2 SPEED programs. Rungs: a lead-in (2-6), maybe a jog before the second
    /// junction, then the kind's junctions. The Trial: lead-in, 3-4 junctions — a
    /// boost-vs-road junction with 12-cell lanes, a second boost junction, a slick
    /// (fast vs goo) junction, the 4th any of W1 speed / W1 goo / boost / slick —
    /// and 1-2 jogs.
    function _speedProgram(uint8 kind, Rng memory g) private pure returns (Prog memory p) {
        // SDAILY (the W2 daily) = the STRIAL program, every 13-stride boost-vs-road junction's boost
        // lane on the WEST — the side the W2 lesson teaches (campaign-trials.md §16 C4)
        if (kind == KIND_STRIAL || kind == KIND_SDAILY) {
            p.lead = uint8(2 + _take(g, 5));
            uint256 nJ = 3 + _take(g, 2);
            uint256 jm;
            uint256 nj = 1 + _take(g, 2);
            for (uint256 i; i < nj; i++) jm |= uint256(1) << (1 + _take(g, nJ - 1));
            uint256 bpos = _take(g, nJ);
            uint256 gpos = _take(g, nJ - 1);
            if (gpos >= bpos) gpos++;
            // a SECOND boost junction among the remaining positions (in order)
            uint256 b2pos = _take(g, nJ - 2);
            for (uint256 j; j <= b2pos; j++) {
                if (j == bpos || j == gpos) b2pos++;
            }
            for (uint256 j; j < nJ; j++) {
                if ((jm >> j) & 1 == 1) {
                    _push(p, OP_JOG, uint8(2 + _take(g, 4)), 0, 0);
                    _push(p, OP_RUN, 1, 0, 0);
                } else if (j > 0) {
                    _push(p, OP_RUN, 1, 0, 0);
                }
                uint8 tex;
                uint8 s;
                if (j == bpos) {
                    // the decisive boost junction: boost vs ROAD, 12-cell lanes — a
                    // driver that keeps to the road lane loses 8 ticks here alone
                    tex = 6;
                    s = 13;
                } else if (j == b2pos) {
                    tex = uint8(5 + _take(g, 2));
                    s = _boostStride(g);
                } else if (j == gpos) {
                    tex = 8;
                    s = uint8(5 + 2 * _take(g, 3));
                } else {
                    tex = [0, 1, 5, 6, 8][_take(g, 5)];
                    s = tex == 5 || tex == 6 ? _boostStride(g) : uint8(5 + 2 * _take(g, 3));
                }
                uint8 f = uint8(_take(g, 2));
                if (kind == KIND_SDAILY && tex == 6 && s == 13) f = 1;
                _push(p, OP_J, s, f, tex);
            }
            return p;
        }
        p.lead = uint8(2 + _take(g, 5));
        bool jog = _take(g, 2) == 1;
        uint8[2] memory tex;
        uint8[2] memory st;
        uint256 n;
        if (kind == KIND_SBOOST) {
            n = 1 + _take(g, 2);
            for (uint256 j; j < n; j++) tex[j] = uint8(5 + _take(g, 2));
        } else {
            n = 2;
            (tex[0], tex[1]) = (8, 8);
            st[0] = uint8(5 + 2 * _take(g, 3));
            st[1] = uint8(5 + 2 * _take(g, 3));
        }
        for (uint256 j; j < n; j++) {
            if (j == 1 && jog) {
                _push(p, OP_JOG, uint8(2 + _take(g, 4)), 0, 0);
                _push(p, OP_RUN, 1, 0, 0);
            } else if (j > 0) {
                _push(p, OP_RUN, 1, 0, 0);
            }
            uint8 s = st[j] != 0 ? st[j] : _boostStride(g);
            _push(p, OP_J, s, uint8(_take(g, 2)), tex[j]);
        }
    }

    // ------------------------------------------------ 2026-10-03 W5 / W6 families
    /// A CARRY junction: stride 5/7, fast side, then (lane mode 2 = random) whether the content sits on
    /// the fast lane head; texture 20 + 2 * isDeposit + onSlow (lanes FAST / ROAD).
    function _carryJ(Prog memory p, Rng memory g, bool deposit, uint256 laneMode)
        private
        pure
        returns (uint256 onFast)
    {
        uint8 s = uint8(5 + 2 * _take(g, 2));
        uint8 f = uint8(_take(g, 2));
        onFast = laneMode == 2 ? _take(g, 2) : laneMode;
        _push(p, OP_J, s, f, uint8(20 + (deposit ? 2 : 0) + (onFast == 1 ? 0 : 1)));
    }

    /// W5 / W6 programs (twin: scratch w56/fgen.js w5program / w6program; the ORDER of takes is the format).
    function _workProgram(uint8 kind, Rng memory g) private pure returns (Prog memory p) {
        p.lead = uint8(2 + _take(g, 5));
        if (kind == KIND_DMIX2) {
            // the W5 DAILY (2026-10-04): TWO deliveries on four carry junctions (no W1 junction),
            // 1-2 jogs; within each pair the item and the deposit sit on OPPOSITE lane types, so a
            // driver that keeps one lane type (or one side) cannot deliver both by habit (twin: scratch
            // gd/fgen.js "dmix2")
            uint256 nj = 1 + _take(g, 2);
            uint256 jm;
            for (uint256 i; i < nj; i++) jm |= uint256(1) << (1 + _take(g, 3));
            uint256 itemFast;
            for (uint256 j; j < 4; j++) {
                if ((jm >> j) & 1 == 1) {
                    _push(p, OP_JOG, uint8(2 + _take(g, 4)), 0, 0);
                    _push(p, OP_RUN, 1, 0, 0);
                } else if (j > 0) {
                    _push(p, OP_RUN, 1, 0, 0);
                }
                if (j % 2 == 0) itemFast = _carryJ(p, g, false, 2);
                else _carryJ(p, g, true, 1 - itemFast);
            }
            return p;
        }
        if (kind >= KIND_FFIELD) {
            _w1Junction(p, g);
            if (kind == KIND_FFIELD) {
                if (_take(g, 2) == 1) _push(p, OP_JOG, uint8(2 + _take(g, 4)), 0, 0);
                // a run of 5-7 with east pockets at rows 2 and 4..d-1
                uint256 d = 5 + _take(g, 3);
                _push(p, OP_RUNE, uint8(d), 2, uint8(4 + _take(g, d - 4)));
            } else {
                _pocketRun(p, g);
                _push(p, OP_JOG, uint8(2 + _take(g, 4)), 0, 0);
                _pocketRun(p, g);
            }
            return p;
        }
        if (kind != KIND_DTRIAL) {
            uint256 lane = kind == KIND_DSLOW ? 0 : 2; // DLANE: fast or slow head at random
            _carryJ(p, g, false, lane);
            if (_take(g, 2) == 0) {
                _push(p, OP_JOG, uint8(2 + _take(g, 4)), 0, 0);
            }
            _push(p, OP_RUN, 1, 0, 0);
            _carryJ(p, g, true, lane);
            return p;
        }
        uint256 nj = 1 + _take(g, 2);
        uint256 jm;
        for (uint256 i; i < nj; i++) jm |= uint256(1) << (1 + _take(g, 2));
        uint256 wpos = _take(g, 3);
        bool deposit;
        for (uint256 j; j < 3; j++) {
            if ((jm >> j) & 1 == 1) {
                _push(p, OP_JOG, uint8(2 + _take(g, 4)), 0, 0);
                _push(p, OP_RUN, 1, 0, 0);
            } else if (j > 0) {
                _push(p, OP_RUN, 1, 0, 0);
            }
            if (j == wpos) {
                uint8 tex = uint8(_take(g, 2));
                uint8 s = uint8(5 + 2 * _take(g, 3));
                _push(p, OP_J, s, uint8(_take(g, 2)), tex);
            } else {
                _carryJ(p, g, deposit, 2);
                deposit = true;
            }
        }
    }

    /// A W1 junction (stride 5/7, side, texture 0 fast/road or 1 road/goo) + a 1-cell spacer — W6's
    /// takes order (stride, side, texture; fgen.js J5).
    function _w1Junction(Prog memory p, Rng memory g) private pure {
        uint8 s = uint8(5 + 2 * _take(g, 2));
        uint8 f = uint8(_take(g, 2));
        _push(p, OP_J, s, f, uint8(_take(g, 2)));
        _push(p, OP_RUN, 1, 0, 0);
    }

    /// A run of 3-5 cells with ONE east plot pocket at row 2..d-1 (fgen.js runE).
    function _pocketRun(Prog memory p, Rng memory g) private pure {
        uint256 d = 3 + _take(g, 3);
        _push(p, OP_RUNE, uint8(d), uint8(2 + _take(g, d - 2)), 0);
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
                if (op == OP_RUNE && p.b[i] != 0 && c + 1 > maxX) maxX = c + 1;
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
            if (p.leadOb != 0) _set(t, W, p.leadOb, 1, p.obByte);
            c = uint256(p.lead) + 1;
            _set(t, W, c, 2, ROAD);
            y = 2;
        }
        for (uint256 i; i < p.n; i++) {
            uint8 op = p.op[i];
            if (op == OP_J) {
                y = _paintJ(t, W, c, y, p.a[i], p.b[i], p.c[i]);
            } else if (op == OP_JOG) {
                uint256 k = p.a[i];
                _set(t, W, c, y + 1, ROAD);
                for (uint256 x = c; x <= c + k; x++) _set(t, W, x, y + 2, ROAD);
                if (p.b[i] != 0) _set(t, W, c + p.b[i], y + 2, p.obByte);
                if (p.c[i] != 0) _set(t, W, c + p.c[i], y + 2, p.obByte);
                c += k;
                y += 2;
            } else {
                for (uint256 d = 1; d <= p.a[i]; d++) _set(t, W, c, y + d, ROAD);
                // OP_RUN: obstacles on the run; OP_RUNE: plot pockets east of it
                (uint256 ox, uint8 ob) = op == OP_RUNE ? (c + 1, PLOT) : (c, p.obByte);
                if (p.b[i] != 0) _set(t, W, ox, y + p.b[i], ob);
                if (p.c[i] != 0) _set(t, W, ox, y + p.c[i], ob);
                y += p.a[i];
            }
        }
        _set(t, W, c, y + 1, FINISH);
        return (uint8(W), uint8(H), t);
    }

    /// One junction block below the cursor row y (centre column c, stride S, fast
    /// lane west iff f == 1, texture tex); returns the merge row. Textures (fast
    /// lane, slow lane): 0 / 3 / 4 (FAST, ROAD), 1 / 2 / 10 (ROAD, GOO), 5 (BOOST,
    /// FAST), 6 (BOOST, ROAD), 8 (FAST, GOO). A boost lane's last cell is ROAD (a
    /// speed-3 car re-entering it from the merge row would hop the 1-row spacer).
    /// Obstacles: 2 a hurdle row, 4 / 10 a crate row (lanes + centre), 3 a crate in
    /// the fast lane, all at the block's mid row.
    function _paintJ(bytes memory t, uint256 W, uint256 c, uint256 y, uint256 S, uint8 f, uint8 tex)
        private
        pure
        returns (uint256)
    {
        (uint8 fast, uint8 slow) = tex == 1 || tex == 2 || tex == 10
            ? (ROAD, GOO)
            : tex == 5 ? (BOOST, FAST) : tex == 6 ? (BOOST, ROAD) : tex == 8 ? (FAST, GOO) : (FAST, ROAD);
        // 20-23 (W5 carry, lanes FAST / ROAD): ITEM (20, 21) or DEPOT (22, 23) on the fast (even) or
        // slow (odd) lane HEAD — painted after the lanes, below
        uint256 R = y + 1;
        _set(t, W, c, R, ROAD);
        (uint256 fx, uint256 sx) = f == 1 ? (c - 1, c + 1) : (c + 1, c - 1);
        for (uint256 rr = R; rr < R + S - 1; rr++) {
            _set(t, W, fx, rr, fast);
            _set(t, W, sx, rr, slow);
        }
        if (fast == BOOST) _set(t, W, fx, R + S - 2, ROAD);
        uint256 mid = R + S / 2;
        if (tex == 2 || tex == 4 || tex == 10) {
            uint8 ob = tex == 2 ? HURDLE : CRATE;
            _set(t, W, c - 1, mid, ob);
            _set(t, W, c, mid, ob);
            _set(t, W, c + 1, mid, ob);
        } else if (tex == 3) {
            _set(t, W, fx, mid, CRATE);
        } else if (tex >= 20) {
            _set(t, W, tex % 2 == 0 ? fx : sx, R, tex < 22 ? ITEM : DEPOT);
        }
        _set(t, W, c - 1, R + S - 1, ROAD);
        _set(t, W, c, R + S - 1, ROAD);
        _set(t, W, c + 1, R + S - 1, ROAD);
        return R + S - 1;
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
