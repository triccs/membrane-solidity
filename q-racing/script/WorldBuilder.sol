// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TrackManager} from "../src/TrackManager.sol";
import {WorldCampaign} from "../src/WorldCampaign.sol";
import {TrackData} from "./TrackData.sol";

/// @title WorldBuilder — shared track-generation + world-registration core
/// @notice Turns the measured curriculum research (movement-curriculum.md
///         M0-M4, research/neural-brain-v1.md findings #21/#24/#25) into
///         on-chain world data for WorldCampaign. Used by both
///         script/RegisterWorlds.s.sol (the deploy artifact) and
///         test/RegisterWorlds.t.sol (its regression test) so the exact
///         same build+register logic runs in both places.
///
///         _buildLadder/_paint are byte-for-byte ports of
///         test/ProductRaceSim.t.sol's helpers (also duplicated verbatim in
///         test/CurriculumM4Sim.t.sol) — identical keccak("track", salt)
///         derivation, so every ladder built here is track-identical to the
///         one the research measured. _buildVenturi is the same byte-for-
///         byte port of test/CurriculumM4Sim.t.sol's helper (keccak(
///         "venturi", salt)). Do not "clean up" these functions independent
///         of their test-file originals — a divergence would silently
///         de-sync the shipped tracks from the measured research.
///
/// @dev This is a LIBRARY, not a contract: every function below is
///      `internal`, so calls are inlined into the caller's own bytecode
///      rather than dispatched via CALL/DELEGATECALL. That means
///      `tm.addTrack(...)` and `wc.registerWorld(...)` execute with the
///      CALLER's msg.sender preserved — whether the caller is
///      RegisterWorlds.run() (broadcaster = the TrackManager/WorldCampaign
///      owner) or the test contract itself (owner, since it deployed both
///      fresh in setUp). No ownership-transfer plumbing needed either way.
library WorldBuilder {
    struct BuildResult {
        uint256 rookie;
        uint256 t1j; // 1J ladder, salt 0xA1
        uint256 t3j; // 3J ladder, salt 0xB2
        uint256[6] pool; // salts 0x60 + i*7, nJ = 6 + (i % 3)
        uint256 venturiA; // venturi salt 0x0A — SHARED between world 1 and world 2
        uint256 venturiB; // venturi salt 0x0B — SHARED between world 1 and world 2
        uint256 venturiE; // venturi salt 0x0E — world 2 only
        uint256 venturi2D; // venturi salt 0x2D — world 2 only (finding #25 "W2D")
        uint256 trial1; // 7J ladder, salt 0x21 — world 1's Trial, never a rung
        uint256 trial2; // venturi salt 0x0C — world 2's Trial, never a rung
        uint32 world1Id; // "Movement" — rootable, default Trial protocol
        uint32 world2Id; // "Venturi" — not rootable, Trial bar 600/100/0
        // ---- World 3 "Jumping" (rootable=false) — the JUMP verb world -------
        // Content is research/w4-jumping-world.md's curriculum: the memo
        // naming predates the 2026-09-05 campaign-order ruling (movement worlds
        // first, JUMPING 3rd, SHOOTING 4th), so "w4" is this THIRD world.
        // Every track is a byte-identical port of test/JumpSim.t.sol's measured
        // funded recipe (test_jump_funded) — same keccak("track", salt) strides
        // and full-hurdle-row geometry, so registered tracks match the measured.
        uint256 jumpR0; // R0 single-hurdle corridor (port of JumpSim._buildR0)
        uint256 hurdle71; // hurdle ladder nJ=6 salt 0x71
        uint256 hurdle7A; // hurdle ladder nJ=7 salt 0x7A
        uint256 hurdle33; // hurdle ladder nJ=8 salt 0x33
        uint256 jumpTrial; // hurdle ladder nJ=6 salt 0xBA — Trial, never a rung
        uint32 world3Id; // "Jumping" — not rootable, Trial bar 600 MEASURED/100/0
        // ---- World 4 "Shooting" (rootable=false) — the SHOOT verb world -----
        // Content is research/w3-shooting-world.md's curriculum (memo "w3" =
        // this FOURTH world under the order ruling). Byte-identical ports of
        // test/ShootingSim.t.sol: in-lane crate ladders sit the crate on the
        // driving line (finding #37's content law) and crate walls span all
        // three lanes.
        uint256 crateR0; // R0 single-crate corridor (port of _buildR0Crate)
        uint256 crate71; // in-lane crate ladder nJ=6 salt 0x71
        uint256 crate7A; // in-lane crate ladder nJ=7 salt 0x7A
        uint256 wall8E; // crate wall nJ=6 salt 0x8E
        uint256 wall97; // crate wall nJ=7 salt 0x97
        uint256 shootTrial; // in-lane crate ladder nJ=8 salt 0xE2 — Trial, not a rung
        uint32 world4Id; // "Shooting" — not rootable, Trial bar 700 MEASURED (breadth shooter 520-686 x40 rotating vs movement-only 773-1000; 40/40 vs 0/40 at 700)
    }

    // ------------------------------------------------------- track builders
    // Verbatim ports — see the file header for why these must stay identical
    // to their test/ProductRaceSim.t.sol / test/CurriculumM4Sim.t.sol originals.

    function _set(bytes memory t, uint256 w, uint256 x, uint256 y, uint8 b) internal pure {
        t[y * w + x] = bytes1(b);
    }

    /// Varied speed ladder with keccak-derived per-track strides and
    /// fast-side pattern. Port of ProductRaceSim.t.sol/_buildLadder.
    function _buildLadder(TrackManager tm, uint8 nJ, uint8 salt) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("track", salt)));
        uint8[] memory strides = new uint8[](nJ);
        uint256 hSum = 4;
        for (uint256 j; j < nJ; j++) {
            uint8[3] memory opts = [uint8(5), 7, 9]; // odd = speed-2 parity
            strides[j] = opts[(rnd >> (j * 4)) % 3];
            hSum += strides[j];
        }
        id = _paint(tm, strides, uint8(hSum), rnd);
    }

    /// Port of ProductRaceSim.t.sol/_paint.
    function _paint(TrackManager tm, uint8[] memory strides, uint8 h, uint256 rnd)
        internal
        returns (uint256 id)
    {
        uint8 w = 7;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x01));
        }
        _set(t, w, 3, 1, 0x18);
        uint256 R = 2;
        for (uint256 j; j < strides.length; j++) {
            uint256 S = strides[j];
            _set(t, w, 3, R, 0x10);
            bool fastLeft = (rnd >> (100 + j)) & 1 == 1;
            (uint256 fx, uint256 sx) = fastLeft ? (uint256(2), uint256(4)) : (uint256(4), uint256(2));
            for (uint256 r = R; r <= R + S - 2; r++) {
                _set(t, w, fx, r, 0x20);
                _set(t, w, sx, r, 0x10);
            }
            _set(t, w, 2, R + S - 1, 0x10);
            _set(t, w, 4, R + S - 1, 0x10);
            _set(t, w, 3, R + S - 1, 0x10);
            R += S;
        }
        _set(t, w, 3, R, 0x14);
        id = tm.addTrack(w, h, t);
    }

    /// Salt-varied venturi ring (line-spread family). Port of
    /// CurriculumM4Sim.t.sol/_buildVenturi.
    function _buildVenturi(TrackManager tm, uint8 salt) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("venturi", salt)));
        uint8 W = 13;
        uint8 H = 13;
        bytes memory t = new bytes(uint256(W) * uint256(H));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x11)); // all wall
        }
        // outer ring corridor: rows 1 & 11 (x 1..11), cols 1 & 11 (y 1..11)
        for (uint256 x = 1; x <= 11; x++) {
            _set(t, W, x, 1, 0x10);
            _set(t, W, x, 11, 0x10);
        }
        for (uint256 y = 1; y <= 11; y++) {
            _set(t, W, 1, y, 0x10);
            _set(t, W, 11, y, 0x10);
        }
        // central block x3..9, y2..10 stays wall (forces the north/south fork)
        // west inner goo lane (x=2, rows 2..10): 2-wide textured west corridor
        for (uint256 y = 2; y <= 10; y++) {
            _set(t, W, 2, y, 0x12);
        }
        // east inner goo descent on ONE half (keccak-picked): the textured side
        bool gooTop = (rnd & 1) == 1;
        if (gooTop) {
            for (uint256 y = 2; y <= 5; y++) {
                _set(t, W, 10, y, 0x12);
            }
        } else {
            for (uint256 y = 7; y <= 10; y++) {
                _set(t, W, 10, y, 0x12);
            }
        }
        // start on west outer lane (row 5/6/7), finish on east outer lane row 6
        uint256 sy = 5 + (rnd >> 1) % 3;
        _set(t, W, 1, sy, 0x18);
        _set(t, W, 11, 6, 0x14);
        id = tm.addTrack(W, H, t);
    }

    // ---------------------------------------------- verb-world track builders
    // Byte-for-byte ports of test/JumpSim.t.sol / test/ShootingSim.t.sol. The
    // sims call their painters `this._paint*(...)` (an external self-call) only
    // to shed a via_ir stack slot once the autopsy helpers had grown those test
    // contracts; here the painters are plain library `internal` functions —
    // each compiles in isolation, so the stack pressure the sims hit does not
    // apply. Strides use the de-arrayed form 5 + 2*sel (== {5,7,9}[sel]), the
    // exact arithmetic the sims settled on; keccak("track", salt) is preserved
    // so every ladder is track-identical to the measured recipe.

    /// R0 single-hurdle corridor — port of JumpSim._buildR0. One full hurdle
    /// row (0xE0) two cells from the start; jump is unavoidable.
    function _buildR0Hurdle(TrackManager tm) internal returns (uint256 id) {
        uint8 w = 7;
        uint8 h = 8;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x01));
        }
        _set(t, w, 3, 1, 0x18);
        _set(t, w, 3, 2, 0x10);
        _set(t, w, 2, 3, 0xE0);
        _set(t, w, 3, 3, 0xE0);
        _set(t, w, 4, 3, 0xE0);
        _set(t, w, 3, 4, 0x10);
        _set(t, w, 3, 5, 0x10);
        _set(t, w, 3, 6, 0x14);
        id = tm.addTrack(w, h, t);
    }

    /// R0 single-crate corridor — port of ShootingSim._buildR0Crate. One crate
    /// (0xF0) dead ahead at range 2.
    function _buildR0Crate(TrackManager tm) internal returns (uint256 id) {
        uint8 w = 7;
        uint8 h = 8;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x01));
        }
        _set(t, w, 3, 1, 0x18);
        _set(t, w, 3, 2, 0x10);
        _set(t, w, 3, 3, 0xF0);
        _set(t, w, 3, 4, 0x10);
        _set(t, w, 3, 5, 0x10);
        _set(t, w, 3, 6, 0x14);
        id = tm.addTrack(w, h, t);
    }

    /// Hurdle ladder (the H-family) — port of JumpSim._buildLadder(nJ, salt,
    /// true) + _paint(hurdles=true): a full 3-lane hurdle row (0xE0) at each
    /// stride midpoint, crossable ONLY by a 2-cell jump.
    function _buildHurdleLadder(TrackManager tm, uint8 nJ, uint8 salt) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("track", salt)));
        uint8[] memory strides = new uint8[](nJ);
        uint256 hSum = 4;
        for (uint256 j; j < nJ; j++) {
            strides[j] = uint8(5 + 2 * ((rnd >> (j * 4)) % 3));
            hSum += strides[j];
        }
        id = _paintHurdle(tm, strides, uint8(hSum), rnd);
    }

    function _paintHurdle(TrackManager tm, uint8[] memory strides, uint8 h, uint256 rnd)
        internal
        returns (uint256 id)
    {
        uint8 w = 7;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x01));
        }
        _set(t, w, 3, 1, 0x18);
        uint256 R = 2;
        for (uint256 j; j < strides.length; j++) {
            uint256 S = strides[j];
            _set(t, w, 3, R, 0x10);
            bool fastLeft = (rnd >> (100 + j)) & 1 == 1;
            (uint256 fx, uint256 sx) = fastLeft ? (uint256(2), uint256(4)) : (uint256(4), uint256(2));
            for (uint256 r = R; r <= R + S - 2; r++) {
                _set(t, w, fx, r, 0x20);
                _set(t, w, sx, r, 0x10);
            }
            if (S >= 5) {
                uint256 hr = R + S / 2;
                _set(t, w, 2, hr, 0xE0);
                _set(t, w, 3, hr, 0xE0);
                _set(t, w, 4, hr, 0xE0);
            }
            _set(t, w, 2, R + S - 1, 0x10);
            _set(t, w, 4, R + S - 1, 0x10);
            _set(t, w, 3, R + S - 1, 0x10);
            R += S;
        }
        _set(t, w, 3, R, 0x14);
        id = tm.addTrack(w, h, t);
    }

    /// In-lane crate ladder (the G1' family, finding #37's driving-line law) —
    /// port of ShootingSim._buildLadder(nJ, salt, true) / JumpSim.
    /// _buildCrateLadder: one crate (0xF0) mid-stride in the FAST lane.
    function _buildCrateLadder(TrackManager tm, uint8 nJ, uint8 salt) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("track", salt)));
        uint8[] memory strides = new uint8[](nJ);
        uint256 hSum = 4;
        for (uint256 j; j < nJ; j++) {
            strides[j] = uint8(5 + 2 * ((rnd >> (j * 4)) % 3));
            hSum += strides[j];
        }
        id = _paintCrate(tm, strides, uint8(hSum), rnd);
    }

    function _paintCrate(TrackManager tm, uint8[] memory strides, uint8 h, uint256 rnd)
        internal
        returns (uint256 id)
    {
        uint8 w = 7;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x01));
        }
        _set(t, w, 3, 1, 0x18);
        uint256 R = 2;
        for (uint256 j; j < strides.length; j++) {
            uint256 S = strides[j];
            _set(t, w, 3, R, 0x10);
            bool fastLeft = (rnd >> (100 + j)) & 1 == 1;
            (uint256 fx, uint256 sx) = fastLeft ? (uint256(2), uint256(4)) : (uint256(4), uint256(2));
            for (uint256 r = R; r <= R + S - 2; r++) {
                _set(t, w, fx, r, 0x20);
                _set(t, w, sx, r, 0x10);
            }
            if (S >= 5) {
                _set(t, w, fx, R + S / 2, 0xF0);
            }
            _set(t, w, 2, R + S - 1, 0x10);
            _set(t, w, 4, R + S - 1, 0x10);
            _set(t, w, 3, R + S - 1, 0x10);
            R += S;
        }
        _set(t, w, 3, R, 0x14);
        id = tm.addTrack(w, h, t);
    }

    /// Crate wall (the G2 family) — port of ShootingSim._buildCrateWall +
    /// _paintWall: a full 3-lane crate row (0xF0) at each stride midpoint.
    function _buildCrateWall(TrackManager tm, uint8 nJ, uint8 salt) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("track", salt)));
        uint8[] memory strides = new uint8[](nJ);
        uint256 hSum = 4;
        for (uint256 j; j < nJ; j++) {
            strides[j] = uint8(5 + 2 * ((rnd >> (j * 4)) % 3));
            hSum += strides[j];
        }
        id = _paintWall(tm, strides, uint8(hSum), rnd);
    }

    function _paintWall(TrackManager tm, uint8[] memory strides, uint8 h, uint256 rnd)
        internal
        returns (uint256 id)
    {
        uint8 w = 7;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x01));
        }
        _set(t, w, 3, 1, 0x18);
        uint256 R = 2;
        for (uint256 j; j < strides.length; j++) {
            uint256 S = strides[j];
            _set(t, w, 3, R, 0x10);
            bool fastLeft = (rnd >> (100 + j)) & 1 == 1;
            (uint256 fx, uint256 sx) = fastLeft ? (uint256(2), uint256(4)) : (uint256(4), uint256(2));
            for (uint256 r = R; r <= R + S - 2; r++) {
                _set(t, w, fx, r, 0x20);
                _set(t, w, sx, r, 0x10);
            }
            if (S >= 5) {
                uint256 cw = R + S / 2;
                _set(t, w, 2, cw, 0xF0);
                _set(t, w, 3, cw, 0xF0);
                _set(t, w, 4, cw, 0xF0);
            }
            _set(t, w, 2, R + S - 1, 0x10);
            _set(t, w, 4, R + S - 1, 0x10);
            _set(t, w, 3, R + S - 1, 0x10);
            R += S;
        }
        _set(t, w, 3, R, 0x14);
        id = tm.addTrack(w, h, t);
    }

    // --------------------------------------------------------- build + wire
    /// Builds every track and registers both worlds. Call ONCE per fresh
    /// TrackManager/WorldCampaign pair (each call mints fresh trackIds and
    /// worldIds; calling twice on the same pair just creates a second,
    /// independent pair of worlds).
    function build(TrackManager tm, WorldCampaign wc) internal returns (BuildResult memory r) {
        // ---- shared content -------------------------------------------
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        r.rookie = tm.addTrack(w, h, tiles);
        r.t1j = _buildLadder(tm, 1, 0xA1);
        r.t3j = _buildLadder(tm, 3, 0xB2);
        for (uint256 i; i < 6; i++) {
            r.pool[i] = _buildLadder(tm, uint8(6 + (i % 3)), uint8(0x60 + i * 7));
        }
        // built ONCE, shared by both worlds' rung lists (finding #24 M4 rung
        // for world 1, finding #25 "W2D" rungs 0/1 for world 2)
        r.venturiA = _buildVenturi(tm, 0x0A);
        r.venturiB = _buildVenturi(tm, 0x0B);
        // world-2-only content
        r.venturiE = _buildVenturi(tm, 0x0E);
        r.venturi2D = _buildVenturi(tm, 0x2D);
        // Trial tracks — NEVER rungs (WorldCampaign._register enforces this)
        r.trial1 = _buildLadder(tm, 7, 0x21);
        r.trial2 = _buildVenturi(tm, 0x0C);

        // ---- World 1 "Movement" -----------------------------------------
        // rootable, DEFAULT Trial protocol (registerWorld's TRIAL_BAR_X10/
        // 100/0 — currently 650 post finding #32's grind-hardening; this
        // call tracks whatever WorldCampaign's live default is, it does not
        // hardcode a bar): ROOKIE -> 1J -> 3J ->
        // the 6-ladder GRR pool -> the 2 line-spread (venturi) M4 rungs.
        // Trial = a 7J ladder that is never trained (finding #21 calibration).
        uint256[] memory rungs1 = new uint256[](11);
        rungs1[0] = r.rookie;
        rungs1[1] = r.t1j;
        rungs1[2] = r.t3j;
        for (uint256 i; i < 6; i++) {
            rungs1[3 + i] = r.pool[i];
        }
        rungs1[9] = r.venturiA;
        rungs1[10] = r.venturiB;
        r.world1Id = wc.registerWorld(rungs1, r.trial1, true);

        // ---- World 2 "Venturi" --------------------------------------------
        // NOT rootable (buds must branch in from a certified world-1 bud —
        // finding #25 "the branch-and-raise path"). The W2D 4-rung venturi
        // ladder, Trial bar 600 (mastery-calibrated for this family, finding
        // #25), DNF 100, engine-default tick budget.
        uint256[] memory rungs2 = new uint256[](4);
        rungs2[0] = r.venturiA;
        rungs2[1] = r.venturiB;
        rungs2[2] = r.venturiE;
        rungs2[3] = r.venturi2D;
        r.world2Id = wc.registerWorldFull(rungs2, r.trial2, false, 600, 100, 0);

        // ---- World 3 "Jumping" ------------------------------------------
        // NOT rootable (a JUMP-verb world — buds are promoted kind-3 brains
        // that branch in from a certified movement bud, raising only the jump
        // column). Rungs = R0 single-hurdle corridor then the funded recipe's
        // 3-track hurdle-ladder rotation (JumpSim.test_jump_funded salts 0x71/
        // 0x7A/0x33, nJ 6/7/8). Trial = a fresh hurdle-ladder draw (salt 0xBA,
        // nJ=6 — the funded run's mastered-class eval h1eval2), never a rung.
        // Bar 600 is MEASURED (2026-09-05, #32 grind protocol: 40 rotating-seed
        // attempts each on the 0xBA trial track). A funded jumper scores 395-552
        // and passes 40/40 at 600, while a movement-only PROMOTED pet is flat
        // 1000 x40 (jump-required geometry is physically ungrindable). The gap
        // (552 vs 1000) is total; 600 sits well inside it. The prior 550 DRAFT
        // would have falsely clipped 2/40 funded runs — 600 restores 40/40.
        // All W3 tracks are NEW — none is shared with W1/W2.
        r.jumpR0 = _buildR0Hurdle(tm);
        r.hurdle71 = _buildHurdleLadder(tm, 6, 0x71);
        r.hurdle7A = _buildHurdleLadder(tm, 7, 0x7A);
        r.hurdle33 = _buildHurdleLadder(tm, 8, 0x33);
        r.jumpTrial = _buildHurdleLadder(tm, 6, 0xBA);
        uint256[] memory rungs3 = new uint256[](4);
        rungs3[0] = r.jumpR0;
        rungs3[1] = r.hurdle71;
        rungs3[2] = r.hurdle7A;
        rungs3[3] = r.hurdle33;
        r.world3Id = wc.registerWorldFull(rungs3, r.jumpTrial, false, 600, 100, 0);

        // ---- World 4 "Shooting" -----------------------------------------
        // NOT rootable (a SHOOT-verb world; same branch-in-and-raise path,
        // masking the fire columns). Rungs = R0 single-crate corridor, the two
        // in-lane crate ladders (ShootingSim salts 0x71/0x7A, nJ 6/7 — DIFFERENT
        // tracks from W3's same-salt hurdle ladders: different builder), then
        // two crate walls (salts 0x8E/0x97, nJ 6/7). Trial = a fresh in-lane
        // crate-ladder draw (salt 0xE2, nJ=8 — the measured mastered-class draw
        // from test_w3_draw_variance), never a rung. Bar 650 is DRAFT (strong
        // band 508-717 rotating). All W4 tracks are NEW.
        r.crateR0 = _buildR0Crate(tm);
        r.crate71 = _buildCrateLadder(tm, 6, 0x71);
        r.crate7A = _buildCrateLadder(tm, 7, 0x7A);
        r.wall8E = _buildCrateWall(tm, 6, 0x8E);
        r.wall97 = _buildCrateWall(tm, 7, 0x97);
        r.shootTrial = _buildCrateLadder(tm, 8, 0xE2);
        uint256[] memory rungs4 = new uint256[](5);
        rungs4[0] = r.crateR0;
        rungs4[1] = r.crate71;
        rungs4[2] = r.crate7A;
        rungs4[3] = r.wall8E;
        rungs4[4] = r.wall97;
        r.world4Id = wc.registerWorldFull(rungs4, r.shootTrial, false, 700, 100, 0);
    }
}
