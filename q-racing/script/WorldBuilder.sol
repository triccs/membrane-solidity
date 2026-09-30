// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TrackManager} from "../src/TrackManager.sol";
import {WorldCampaign} from "../src/WorldCampaign.sol";
import {WorldRegistry, MS_WIN_EVENT_COUNT} from "../src/WorldRegistry.sol";
import {TrackData} from "./TrackData.sol";
import {WorldFamilyGen} from "../src/WorldFamilyGen.sol";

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
    /// World 1's Trial bar on the lead-in trial (research/inverted-ghost.md
    /// §11, MEASURED 2026-09-28, test/W1TrialGrindSim.t.sol, #32 protocol,
    /// 40 rotating-seed Trials per bud): see the W1 block in build().
    uint32 internal constant W1_TRIAL_BAR_X10 = 700;

    struct BuildResult {
        uint256 rookie;
        uint256 t1j; // 1J ladder, salt 0xA1
        uint256 t3j; // 3J ladder, salt 0xB2
        uint256[6] pool; // salts 0x60 + i*7, nJ = 6 + (i % 3)
        uint256 venturiA; // venturi salt 0x0A — SHARED between world 1 and world 2
        uint256 venturiB; // venturi salt 0x0B — SHARED between world 1 and world 2
        uint256 venturiE; // venturi salt 0x0E — world 2 only
        uint256 venturi2D; // venturi salt 0x2D — world 2 only (finding #25 "W2D")
        uint256 trial1; // lead-in 7J ladder, salt 0x21 (buildLeadLadder L=4) — world 1's Trial, never a rung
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
        // ---- World 5 "Delivery" (rootable=false) — the CARRY verb world ------
        // Content is research/verb-frontier.md's CARRY verb (owner-greenlit
        // 2026-09-06) as measured by test/CarrySim.t.sol: contact pickup on an
        // ITEM tile (0x90) with empty hands, contact drop + EV_DELIVER on a
        // DEPOSIT tile (0xA0) while holding. TABULAR-only in v1 (the holding
        // bit is the first internal-state sense; NN carry is deferred).
        // R0 "porter corridor" is a byte-for-byte port of the R0 idiom
        // (JumpSim._buildR0/ShootingSim._buildR0Crate): single item -> single
        // deposit, straight corridor, no fork. R1 "shuttle" is a byte-for-byte
        // port of CarrySim's M-CAR1 (the measured 24/24 perfect loop). R2
        // "fork" is NEW geometry (not measured by CarrySim): two single-row
        // fork/merge segments — an item fork then a deposit fork — so the
        // efficient line is gated on carry state (empty -> item branch,
        // holding -> deposit branch); either branch is always passable, a
        // wrong choice only forfeits that segment's delivery-reward
        // opportunity, never a dead end. Trial = "delivery run", FRESH
        // geometry (never a rung) combining a fork-gated item, a second
        // on-line item (no fork), and a fork-gated deposit.
        uint256 w5R0; // porter corridor (single item + single deposit)
        uint256 w5R1; // shuttle (CarrySim M-CAR1 port)
        uint256 w5R2; // fork (item fork then deposit fork)
        uint256 w5Trial; // delivery run — Trial, never a rung
        uint32 world5Id; // "Delivery" — not rootable; rungs R0 + w5Lane[0..3], Trial = lane ladder (2026-09-30, dailies-difficulty.md §5.2), bar 14 (NN #32 grind)
        uint256[4] w5Lane; // 2026-09-30 NN curriculum: the four lane-ladder rungs
        uint256 w5TrialV0; // the pre-2026-09-30 "delivery run" Trial (built, no longer registered)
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

    /// LEAD-IN LADDER (2026-09-28, research/inverted-ghost.md §11 — the W1
    /// Trial luck-proofing, MEASURED by test/W1TrialGrindSim.t.sol). The
    /// _buildLadder(nJ, salt) ladder (same keccak("track", salt) strides and
    /// fast sides), shifted right, whose start is moved to the WEST end of an
    /// `L`-cell horizontal corridor on row 1 that drops into the ladder's top:
    ///   row 1:  # g S . . . . #      (g = goo behind the start, S = start)
    ///   row 2:  # # # # # # . #      (the drop = the old start cell)
    ///   row 3+: the ladder, centre column L + 1
    /// Every cell of the lead-in is a state the W1 ROOKIE / venturi rungs teach
    /// (walls above+below, road left+right -> RIGHT; the start sees goo behind
    /// it) and NO ladder contains, so a single-rung ladder memorizer meets two
    /// unseen tabular states before the ladder even starts; the drop and the
    /// ladder are byte-for-byte ladder states.
    function buildLeadLadder(TrackManager tm, uint8 nJ, uint8 salt, uint8 L) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("track", salt)));
        (uint8[] memory strides, uint256 hSum) = _leadStrides(nJ, rnd);
        uint256 w = uint256(L) + 5; // centre column L + 1, 3 columns to its right
        bytes memory t = new bytes(w * hSum);
        for (uint256 i; i < t.length; i++) t[i] = bytes1(uint8(0x01));
        _set(t, w, 1, 1, 0x12);
        _set(t, w, 2, 1, 0x18);
        for (uint256 x = 3; x <= uint256(L) + 1; x++) _set(t, w, x, 1, 0x10);
        _set(t, w, uint256(L) + 1, 2, 0x10);
        _paintLeadBody(t, w, uint256(L) + 1, strides, rnd);
        id = tm.addTrack(uint8(w), uint8(hSum), t);
    }

    function _leadStrides(uint8 nJ, uint256 rnd) private pure returns (uint8[] memory strides, uint256 hSum) {
        strides = new uint8[](nJ);
        hSum = 5;
        for (uint256 j; j < nJ; j++) {
            strides[j] = uint8(5 + 2 * ((rnd >> (j * 4)) % 3));
            hSum += strides[j];
        }
    }

    /// The _paint ladder body from row 3, centre column c; finish below it.
    function _paintLeadBody(bytes memory t, uint256 w, uint256 c, uint8[] memory strides, uint256 rnd) private pure {
        uint256 R = 3;
        for (uint256 j; j < strides.length; j++) {
            uint256 S = strides[j];
            _set(t, w, c, R, 0x10);
            (uint256 fx, uint256 sx) = (rnd >> (100 + j)) & 1 == 1 ? (c - 1, c + 1) : (c + 1, c - 1);
            for (uint256 y = R; y <= R + S - 2; y++) {
                _set(t, w, fx, y, 0x20);
                _set(t, w, sx, y, 0x10);
            }
            _set(t, w, c - 1, R + S - 1, 0x10);
            _set(t, w, c + 1, R + S - 1, 0x10);
            _set(t, w, c, R + S - 1, 0x10);
            R += S;
        }
        _set(t, w, c, R, 0x14);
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

    // -------------------------------------------------- W5 (CARRY) track builders
    // Hand-painted via _set (as CarrySim.t.sol's own W5-source tracks are —
    // no keccak salting for this verb family), per the tile bytes TileTable
    // reserves for CARRY: ITEM = 0x90 (PICKUP_ITEM), DEPOT = 0xA0 (BELT).
    // WALL uses CarrySim's own 0x11 (not the ladder-family's 0x01) so this
    // family stays byte-identical to the measured CarrySim source where it
    // is a direct port (R1).

    uint8 internal constant W5_WALL = 0x11;
    uint8 internal constant W5_ROAD = 0x10;
    uint8 internal constant W5_START = 0x18;
    uint8 internal constant W5_FIN = 0x14;
    uint8 internal constant W5_ITEM = 0x90; // TileTable.PICKUP_ITEM
    uint8 internal constant W5_DEPOT = 0xA0; // TileTable.BELT

    /// W5 LANE LADDER (2026-09-30): WorldFamilyGen.laneLadder with 4 strides
    /// packed one byte each in `strides` (stride j = byte j, low first), item /
    /// deposit / item / deposit, fast-left and on-fast-lane bit j per stride.
    function _buildW5Lane(TrackManager tm, uint32 strides, uint256 fastLeftBits, uint256 onFastBits)
        internal
        returns (uint256 id)
    {
        uint8[] memory S = new uint8[](4);
        for (uint256 j; j < 4; j++) S[j] = uint8(strides >> (j * 8));
        (bytes memory t, uint8 w, uint8 h) = WorldFamilyGen.laneLadder(S, fastLeftBits, hex"90a090a0", onFastBits);
        id = tm.addTrack(w, h, t);
    }

    /// W5 R0 "porter corridor" — the CARRY-verb intro rung. A 1-wide
    /// corridor with ONE item then ONE deposit on the driving line, no
    /// fork: the simplest possible pickup->deliver loop. Same R0 idiom as
    /// JumpSim._buildR0Hurdle / ShootingSim._buildR0Crate (single obstacle,
    /// straight shot to finish), extended by 2 rows to fit both tiles.
    function _buildW5R0(TrackManager tm) internal returns (uint256 id) {
        uint8 w = 7;
        uint8 h = 9;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(W5_WALL);
        }
        _set(t, w, 3, 1, W5_START);
        _set(t, w, 3, 2, W5_ROAD);
        _set(t, w, 3, 3, W5_ITEM);
        _set(t, w, 3, 4, W5_ROAD);
        _set(t, w, 3, 5, W5_ROAD);
        _set(t, w, 3, 6, W5_DEPOT);
        _set(t, w, 3, 7, W5_ROAD);
        _set(t, w, 3, 8, W5_FIN); // BFS anchor; noFinish under EVENT_COUNT
        id = tm.addTrack(w, h, t);
    }

    /// W5 R1 "shuttle" — byte-for-byte port of CarrySim's M-CAR1 (the
    /// measured 24/24 perfect loop, CarrySim.t.sol:82-99): a 1-wide
    /// vertical dead-end lane, deposit bay at the top (row1), start below
    /// it (row2), 3 items down the lane (rows 3-5), finish ANCHOR at the
    /// dead end (row6). Descending toward the items is +progress; the
    /// come-back to the deposit pays a small -progress the deliverReward
    /// dominates.
    function _buildW5R1(TrackManager tm) internal returns (uint256 id) {
        uint8 w = 3;
        uint8 h = 8;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(W5_WALL);
        }
        _set(t, w, 1, 1, W5_DEPOT); // deposit bay
        _set(t, w, 1, 2, W5_START);
        _set(t, w, 1, 3, W5_ITEM);
        _set(t, w, 1, 4, W5_ITEM);
        _set(t, w, 1, 5, W5_ITEM);
        _set(t, w, 1, 6, W5_FIN); // BFS anchor, dead end
        id = tm.addTrack(w, h, t);
    }

    /// W5 R2 "fork" — NEW geometry (not a CarrySim port): branching routes
    /// where the EFFICIENT line depends on carrying state. Two single-row
    /// fork/merge segments, the same fork-then-merge idiom _paint's
    /// fast/slow speed lanes use (generalized from speed to carry payload):
    /// a fork row has all 3 columns open (center + both lanes, so it is
    /// reachable purely by the horizontal step within that row) with one
    /// lane carrying content; the very next row re-merges all 3 columns.
    /// Fork 1 gates an ITEM in the left lane (route there while empty);
    /// fork 2 gates the DEPOSIT in the right lane (route there while
    /// holding). Both lanes are ALWAYS open and merge back to center — a
    /// wrong branch never walls the pet, it only forfeits that segment's
    /// delivery-reward opportunity (the "tempo loss" the content law
    /// requires; there is no explicit extra-tick penalty since both lanes
    /// are the same length — GUESS: flagged for the integrator, see
    /// W5DeliverySim.t.sol's header).
    function _buildW5R2(TrackManager tm) internal returns (uint256 id) {
        uint8 w = 7;
        uint8 h = 8;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(W5_WALL);
        }
        _set(t, w, 3, 1, W5_START);
        // fork 1: item (left) vs plain (right), all 3 columns open
        _set(t, w, 2, 2, W5_ITEM);
        _set(t, w, 3, 2, W5_ROAD);
        _set(t, w, 4, 2, W5_ROAD);
        // merge 1
        _set(t, w, 2, 3, W5_ROAD);
        _set(t, w, 3, 3, W5_ROAD);
        _set(t, w, 4, 3, W5_ROAD);
        // center gap between forks
        _set(t, w, 3, 4, W5_ROAD);
        // fork 2: plain (left) vs deposit (right), all 3 columns open
        _set(t, w, 2, 5, W5_ROAD);
        _set(t, w, 3, 5, W5_ROAD);
        _set(t, w, 4, 5, W5_DEPOT);
        // merge 2
        _set(t, w, 2, 6, W5_ROAD);
        _set(t, w, 3, 6, W5_ROAD);
        _set(t, w, 4, 6, W5_ROAD);
        _set(t, w, 3, 7, W5_FIN);
        id = tm.addTrack(w, h, t);
    }

    /// W5 TRIAL "delivery run" — FRESH geometry, never a rung (certification
    /// is transfer). Combines both rungs' skills: a fork-gated item (R2's
    /// idiom), a second item directly on the line (R0's idiom, no fork),
    /// then a fork-gated deposit. MEASURE: this geometry is UNMEASURED —
    /// the grind lane's #32-protocol run (W5DeliverySim.t.sol) sizes the
    /// real trialBarX10 against it; the 44-tick budget (CarrySim's own
    /// TICKS) is generous for a 9-row corridor with 2 short fork detours.
    function _buildW5Trial(TrackManager tm) internal returns (uint256 id) {
        uint8 w = 7;
        uint8 h = 10;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(W5_WALL);
        }
        _set(t, w, 3, 1, W5_START);
        // fork item #1
        _set(t, w, 2, 2, W5_ITEM);
        _set(t, w, 3, 2, W5_ROAD);
        _set(t, w, 4, 2, W5_ROAD);
        // merge
        _set(t, w, 2, 3, W5_ROAD);
        _set(t, w, 3, 3, W5_ROAD);
        _set(t, w, 4, 3, W5_ROAD);
        _set(t, w, 3, 4, W5_ROAD);
        // item #2, on the line, no fork
        _set(t, w, 3, 5, W5_ITEM);
        _set(t, w, 3, 6, W5_ROAD);
        // fork deposit
        _set(t, w, 2, 7, W5_ROAD);
        _set(t, w, 3, 7, W5_ROAD);
        _set(t, w, 4, 7, W5_DEPOT);
        // merge
        _set(t, w, 2, 8, W5_ROAD);
        _set(t, w, 3, 8, W5_ROAD);
        _set(t, w, 4, 8, W5_ROAD);
        _set(t, w, 3, 9, W5_FIN);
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
        // W1: the 0x21 7J ladder behind a 4-cell lead-in corridor (2026-09-28
        // luck-proofing — the bare ladder let single-rung memorizers certify).
        r.trial1 = buildLeadLadder(tm, 7, 0x21, 4);
        r.trial2 = _buildVenturi(tm, 0x0C);

        // ---- World 1 "Movement" -----------------------------------------
        // rootable: ROOKIE -> 1J -> 3J -> the 6-ladder GRR pool -> the 2
        // line-spread (venturi) M4 rungs. Trial = the lead-in 7J ladder,
        // never trained, bar W1_TRIAL_BAR_X10 / DNF 100 / engine ticks.
        // LUCK-PROOFED 2026-09-28 (research/inverted-ghost.md §11,
        // test/W1TrialGrindSim.t.sol, 8 seeds x 40 rotating-seed Trials):
        // on the old bare 7J ladder (bar 650) single-rung TABULAR memorizers
        // certified — 3J 5/8 seeds, 6J 4/8, 7J 3/8, 8J 4/8 — and no bar
        // separated them (memorizer best mean 368 < curriculum worst 627).
        // Every lead-in cell is a ROOKIE/venturi state no ladder contains:
        // all 48 single-rung memorizers (3J/6J/7J/8J/ROOKIE/venturi x 8)
        // pass 0 of 1920 attempts at any bar <= 800 (best mean 803), BLIND
        // 0; the curriculum certifies 7 of 8 seeds 40/40 at 700 (worst
        // 661; the 8th fails the old trial too).
        uint256[] memory rungs1 = new uint256[](11);
        rungs1[0] = r.rookie;
        rungs1[1] = r.t1j;
        rungs1[2] = r.t3j;
        for (uint256 i; i < 6; i++) {
            rungs1[3 + i] = r.pool[i];
        }
        rungs1[9] = r.venturiA;
        rungs1[10] = r.venturiB;
        r.world1Id = wc.registerWorldFull(rungs1, r.trial1, true, W1_TRIAL_BAR_X10, 100, 0);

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

        // ---- World 5 "Delivery" ------------------------------------------
        // NOT rootable (a CARRY-verb world; branch-in from a certified
        // movement bud, the same budFromBud path as W3/W4). Rungs = R0
        // "porter corridor" (single item -> single deposit, no fork), R1
        // "shuttle" (byte-for-byte CarrySim M-CAR1 port, the measured 24/24
        // perfect loop), R2 "fork" (branching routes gated on carry state).
        // Trial = "delivery run", FRESH geometry combining a fork-gated
        // item, a second on-line item, and a fork-gated deposit — never a
        // rung. carryEnabled=true, deliverReward=40 (CarrySim's measured
        // DREWARD — the value that dominates the small finish-progress
        // gradient), deliverTeam=false (individual credit, owner default
        // per finding #47), winCondition=EVENT_COUNT, winEventClass=
        // EV_DELIVER(3), winEventTeam=false. tileClasses declares the two
        // CARRY tile bytes (0x90 item, 0xA0 deposit).
        //
        // [SUPERSEDED 2026-09-30 — the old Trial + tabular; bar 14 below]
        // trialBarX10 = 12 MEASURED (2026-09-06, #32 grind protocol,
        // test/W5DeliverySim.t.sol, 3 arms x 40 rotating-seed trials on the
        // registered geometry: INTENDED 16-20 -> 40/40 at 12, BLIND max 2
        // and MEMORIZER(R0-only) max 7 -> both 0/40; mid-gap of the perfect-
        // separation window (7,16]). EVENT_COUNT scoring is INVERTED vs the
        // finish-time worlds above: meanX10 = deliveries*10/8, certified
        // when meanX10 >= trialBarX10 (higher is better) — 12 means
        // "average >=1.2 deliveries/race" of the 2 on the trial track. NB
        // the old 20 placeholder equaled the THEORETICAL CEILING
        // (2 items x 8 races x 10/8 = 20, items don't respawn), at which
        // even the fully-trained arm passed only 16/40.
        r.w5R0 = _buildW5R0(tm);
        r.w5R1 = _buildW5R1(tm);
        r.w5R2 = _buildW5R2(tm);
        r.w5TrialV0 = _buildW5Trial(tm);
        // 2026-09-30 NN CURRICULUM (research/dailies-difficulty.md §5.2): the
        // fork corridors above (R1 shuttle, R2 fork, the "delivery run" Trial)
        // certified 0-1 of 12 NN buds in 2400 races even after the NN carry
        // sense fix — a Genesis down-driver never meets a pure side choice, and
        // R1's deposit-behind loop taught "holding -> go up". The world now
        // trains on R0 + four LANE LADDERS (WorldFamilyGen.laneLadder: necked
        // speed-ladder strides, the item / deposit on the fast or slow lane
        // head, all four fast/slow x item/deposit combinations covered) and
        // certifies on a fresh lane ladder whose layout defeats every fixed
        // lane habit (always-fast 0 or 1 delivery, always-left / right 0,
        // always-slow 1; the lit-lane reader 2). R1 / R2 / the old Trial stay
        // built (track ids stable) but are no longer registered.
        r.w5Lane[0] = _buildW5Lane(tm, 0x07050705, 5, 10);  // S 5,7,5,7  fast L,R,L,R  item slow / deposit fast
        r.w5Lane[1] = _buildW5Lane(tm, 0x05070507, 10, 5);  // S 7,5,7,5  fast R,L,R,L  item fast / deposit slow
        r.w5Lane[2] = _buildW5Lane(tm, 0x05050505, 3, 0);   // S 5x4      fast L,L,R,R  all on the slow lane
        r.w5Lane[3] = _buildW5Lane(tm, 0x07070707, 12, 15); // S 7x4      fast R,R,L,L  all on the fast lane
        r.w5Trial = _buildW5Lane(tm, 0x07050705, 9, 12);    // S 5,7,5,7  fast L,R,R,L  slow, slow, fast, fast
        uint256[] memory rungs5 = new uint256[](5);
        rungs5[0] = r.w5R0;
        for (uint256 i; i < 4; i++) rungs5[1 + i] = r.w5Lane[i];
        WorldRegistry.ModeSpec memory w5Mode;
        // NB MS_WIN_EVENT_COUNT is the file-level constant (Solidity cannot resolve
        // `WorldRegistry.WIN_EVENT_COUNT` — ContractName.publicConstant never compiles).
        w5Mode.winCondition = MS_WIN_EVENT_COUNT;
        w5Mode.winEventClass = 3; // QRaceEngine EV_DELIVER (no public constant to mirror)
        w5Mode.winEventTeam = false;
        w5Mode.carryEnabled = true;
        w5Mode.deliverReward = 40; // CarrySim's measured DREWARD
        w5Mode.deliverTeam = false; // individual credit (owner default, finding #47)
        w5Mode.tileClasses = hex"90a0"; // PICKUP_ITEM (0x90), BELT (0xA0)
        // trialBarX10 = 14 RE-MEASURED ON NN 2026-09-30 (research/dailies-difficulty.md
        // §5.3, #32 grind, 40 rotating-seed Trials per arm on the lane-ladder
        // Trial): every control (untrained branch-in, BLANK, R0-only MEM, W1/W6-
        // certified off-world, fixed-budget TRN arms stuck on a lane habit) max
        // 11-12 — a lane habit delivers exactly 1 of 2 per race (meanX10 10);
        // every lit-lane reader min 17. Bar 14 = mid of the (12, 17] gap.
        r.world5Id = wc.registerWorldMode(rungs5, r.w5Trial, false, 14, 100, 44, w5Mode);
    }
}
