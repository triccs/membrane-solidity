// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {QBrainLib} from "../src/QBrainLib.sol";
import {TrackData} from "../script/TrackData.sol";
import {ReplayLog} from "./ReplayLog.sol";

/// P3 STAGE 2 (research/p3-staging.md S2): brain kind 3 — an OUT=9 COMPOSITE-verb
/// MLP (actions 0-3 move d; 4-7 move-and-FIRE with cone auto-aim on the pre-move
/// heading, then move d=a-4; 8 = JUMP over a HURDLE along heading), the PROMOTE
/// op, the per-action-column nnTrainMask, and per-decision LEGAL-ACTION masking.
/// Covers, in order:
///   (a) forwardMLP9 kernel parity on a hand-set weight pattern;
///   (b) PROMOTE preserves movement q (hence argmax) EXACTLY, new columns zero;
///   (c) nnTrainMask 0x0F0 trains only fire columns, W1/movement/JUMP frozen;
///   (d) STRAFE-FIRE resolves along the PRE-move heading while moving perpendicular
///       (fire down + move left); fire is ILLEGAL — never chosen — when a wall
///       blocks the scan or no crate is in range (legal-action masking, the
///       ShootingSim fix 2026-09-05);
///   (e) JUMP hops a blocker to a road destination; a wall landing makes JUMP
///       illegal (never chosen, so it can never bounce);
///   (f) LEGALITY LOCK: a promoted child's greedy trajectory on a plain track
///       equals its kind-2 parent's, and masked fire-column training cannot
///       change plain-track behavior (byte-identical replay);
///   (g) a fresh kind-3 pet completes a training race on a crate track.
contract Kind3Test is Test {
    TrackManager tm;
    QRaceEngine engine;

    uint8 constant CRATE = 0xF0;

    // QBrainLib kind-3 layout (mirrors the library constants)
    uint256 constant HID = 16;
    uint256 constant OUT9 = 9;
    uint256 constant OFF9_B1 = 1152;
    uint256 constant OFF9_W2 = 1168;
    uint256 constant MLP9_PARAMS = 1321;
    uint256 constant MLP9_WORDS = 83;
    uint256 constant MLP_PARAMS = 1236; // kind 2
    uint256 constant OFF_W2 = 1168; // kind 2 W2 base
    int256 constant SUB = 256;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
    }

    // ---------------------------------------------------------------- helpers

    uint8 constant HURDLE = 0xE0;

    function ch(bytes1 c) internal pure returns (uint8 v) {
        if (c == "#") v = 0x11; else if (c == ".") v = 0x10;
        else if (c == "S") v = 0x18; else if (c == "F") v = 0x14;
        else if (c == "C") v = CRATE;
        else if (c == "H") v = HURDLE;
        else v = 0x00;
    }

    function build(string[6] memory rows) internal pure returns (bytes memory t) {
        t = new bytes(18);
        for (uint256 y; y < 6; y++) {
            bytes memory b = bytes(rows[y]);
            for (uint256 x; x < 3; x++) t[y * 3 + x] = bytes1(ch(b[x]));
        }
    }

    function build7(string[7] memory rows) internal pure returns (bytes memory t) {
        t = new bytes(21);
        for (uint256 y; y < 7; y++) {
            bytes memory b = bytes(rows[y]);
            for (uint256 x; x < 3; x++) t[y * 3 + x] = bytes1(ch(b[x]));
        }
    }

    function addRookie() internal returns (uint256 id) {
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        return tm.addTrack(w, h, tiles);
    }

    /// poke a Q8.8 int16 value into packed weight word array `w` at param `idx`
    function poke(uint256[] memory w, uint256 idx, int256 v) internal pure {
        uint256 wi = idx / 16;
        uint256 li = idx % 16;
        w[wi] = (w[wi] & ~(uint256(0xFFFF) << (li * 16))) | (uint256(uint16(int16(v))) << (li * 16));
    }

    /// read a packed int16 lane back as int256
    function lane(uint256[] memory w, uint256 idx) internal pure returns (int256) {
        uint256 wi = idx / 16;
        uint256 li = idx % 16;
        return int256(int16(uint16(w[wi] >> (li * 16))));
    }

    /// unpack packed words into an int256 param array (16 int16 lanes/word)
    function unpack(uint256[] memory w, uint256 nParams) internal pure returns (int256[] memory m) {
        m = new int256[](nParams);
        for (uint256 i; i < nParams; i++) m[i] = lane(w, i);
    }

    /// A kind-3 brain that ALWAYS emits action `col` regardless of state: W1 = 0
    /// (state-independent), b1 = 1.0 (positive hidden acts), one W2 column set
    /// large-positive so its q dominates every row.
    function installConstBrain(uint256 id, uint8 col) internal {
        engine.setBrainKind(id, 3, 1);
        uint256[] memory w = new uint256[](MLP9_WORDS);
        for (uint256 j; j < HID; j++) {
            poke(w, OFF9_B1 + j, 1 * SUB); // b1[j] = 1.0 -> h[j] = 1.0 (leaky ReLU passes)
            poke(w, OFF9_W2 + j * OUT9 + col, 8 * SUB); // dominant column
        }
        engine.setNNBrainWeights(id, w);
    }

    /// Variant with a deterministic FALLBACK: primary column dominates whenever
    /// legal; when the legality mask excludes it, the strictly-second `fallback`
    /// column wins (no coin-flip wandering in legality tests).
    function installBrainWithFallback(uint256 id, uint8 primary, uint8 backup) internal {
        engine.setBrainKind(id, 3, 1);
        uint256[] memory w = new uint256[](MLP9_WORDS);
        for (uint256 j; j < HID; j++) {
            poke(w, OFF9_B1 + j, 1 * SUB);
            poke(w, OFF9_W2 + j * OUT9 + primary, 8 * SUB);
            poke(w, OFF9_W2 + j * OUT9 + backup, 4 * SUB);
        }
        engine.setNNBrainWeights(id, w);
    }

    /// non-training solo race, returns the replay pbp stream
    function race(uint256 track, uint256 carId, uint32 seed) internal returns (bytes memory pbp) {
        uint256[] memory ids = new uint256[](1);
        ids[0] = carId;
        QRaceEngine.RaceCfg memory cfg;
        cfg.seed = seed;
        cfg.raceEps = new uint8[](0); // pure greedy
        vm.recordLogs();
        engine.runRace(address(this), ids, track, cfg);
        (,, pbp,) = ReplayLog.last(vm.getRecordedLogs());
    }

    /// count crateSmash (bit3) flags across a replay
    function smashCount(bytes memory pbp) internal pure returns (uint256 c) {
        for (uint256 t; t < pbp.length / 3; t++) if (uint8(pbp[t * 3 + 2]) & 8 != 0) c++;
    }

    // ------------------------------------------------------ (a) kernel parity

    /// forwardMLP9 on a hand-set tiny pattern reproduces the exact Q row,
    /// exercising the b1 add, an active W1 row, leaky ReLU (1/8, truncating),
    /// the >>15 arithmetic-shift Q8.8 scale, and a negative output column.
    function test_forwardMLP9_kernel_parity() public pure {
        int256[] memory m = new int256[](MLP9_PARAMS);
        // W1: column 5 feeds hidden 0 (+2.0) and hidden 1 (-8.0 -> leaky -1.0)
        m[5 * 16 + 0] = 2 * SUB; // W1[5][0]
        m[5 * 16 + 1] = -8 * SUB; // W1[5][1]
        // W2 (OFF9_W2 + j*9 + a)
        m[OFF9_W2 + 0 * 9 + 0] = 1 * SUB; // W2[0][0]
        m[OFF9_W2 + 0 * 9 + 2] = -1 * SUB; // W2[0][2]
        m[OFF9_W2 + 0 * 9 + 4] = 3 * SUB; // W2[0][4] (strafe-fire up)
        m[OFF9_W2 + 1 * 9 + 0] = 1 * SUB; // W2[1][0]

        uint256[] memory active = new uint256[](1);
        active[0] = 5;

        int256[9] memory q;
        int256[16] memory h;
        QBrainLib.forwardMLP9(m, active, q, h);

        // h[0]=2.0, h[1]=leaky(-8.0)=-1.0 (xSUB internally)
        assertEq(q[0], 2, "q[0] = (1*2 + 1*-1)");
        assertEq(q[1], 0, "q[1]");
        assertEq(q[2], -4, "q[2] negative column, arithmetic shift");
        assertEq(q[3], 0, "q[3]");
        assertEq(q[4], 12, "q[4] = 3*2");
        for (uint256 a = 5; a < 9; a++) assertEq(q[a], 0, "unset columns are zero");
    }

    // ------------------------------------------------------------ (b) PROMOTE

    /// PROMOTE a briefly-trained kind-2 brain into kind 3: W1 verbatim, the four
    /// movement W2 columns verbatim, the five new columns (4-8) and biases zero.
    /// Movement q is therefore byte-identical (greedy movement choice preserved).
    function test_promote_preserves_movement_and_zeros_new_columns() public {
        uint256 parent = uint256(keccak256("promote-parent"));
        uint256 child = uint256(keccak256("promote-child"));
        uint256 rk = addRookie();

        engine.setBrainKind(parent, 2, 12345);
        uint256[] memory ids = new uint256[](1);
        ids[0] = parent;
        for (uint32 s; s < 80; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            cfg.epsPct = 60;
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.seed = 4000 + s * 137;
            engine.runRace(address(this), ids, rk, cfg);
        }

        engine.promoteBrain(parent, child, 999);

        (uint8 pk, uint256[] memory pw) = engine.getNNBrain(parent);
        (uint8 ck, uint256[] memory cw) = engine.getNNBrain(child);
        assertEq(pk, 2, "parent stays kind 2");
        assertEq(ck, 3, "child is kind 3");
        assertEq(cw.length, MLP9_WORDS, "child has 83 words");

        // W1 params 0..1151 occupy words 0..71 identically in both packings
        for (uint256 i; i < 72; i++) assertEq(pw[i], cw[i], "W1 copied verbatim");
        // movement W2 columns copied into the 9-wide layout; new columns zero
        for (uint256 j; j < HID; j++) {
            for (uint256 a; a < 4; a++) {
                assertEq(
                    lane(pw, OFF_W2 + j * 4 + a),
                    lane(cw, OFF9_W2 + j * 9 + a),
                    "movement W2 column copied"
                );
            }
            for (uint256 a = 4; a < 9; a++) {
                assertEq(lane(cw, OFF9_W2 + j * 9 + a), 0, "new column zero");
            }
        }

        // Function-level proof: movement q byte-identical, new columns q == 0,
        // across a spread of observation hashes (exact argmax preservation).
        int256[] memory pm = unpack(pw, MLP_PARAMS);
        int256[] memory cm = unpack(cw, MLP9_PARAMS);
        uint32[8] memory hashes =
            [uint32(0x4444), 0x0444, 0x4404, 0x4044, 0x4440, 0x3333, 0x1234, 0x0000];
        for (uint256 k; k < hashes.length; k++) {
            uint256[] memory active = QBrainLib.activeFromHash(hashes[k]);
            int256[4] memory qu2;
            int256[16] memory h2;
            QBrainLib.forwardMLP(pm, active, qu2, h2);
            int256[9] memory qu3;
            int256[16] memory h3;
            QBrainLib.forwardMLP9(cm, active, qu3, h3);
            for (uint256 a; a < 4; a++) assertEq(qu2[a], qu3[a], "movement q identical");
            for (uint256 a = 4; a < 9; a++) assertEq(qu3[a], 0, "new column q zero");
        }
    }

    // --------------------------------------------------------- (c) nnTrainMask

    /// Training a kind-3 brain with mask 0x0F0 (strafe-fire columns 4-7) trains
    /// ONLY a fire column: W1, b1, the movement columns (0-3), and the JUMP
    /// column (8) stay byte-identical, while the fired column changes. Uses the
    /// DESCENDING crate corridor: the crate lies along the initial down heading,
    /// so fire is LEGAL at the start line (the ascending corridor's crate is
    /// behind a wall from the start heading and fire would never be selectable).
    function test_nnTrainMask_fire_only_freezes_the_rest() public {
        uint256 id = uint256(keccak256("mask-car"));
        uint256 trk = crateCorridorDown();
        installConstBrain(id, 5); // always action 5 = fire (down) + move down

        (, uint256[] memory before) = engine.getNNBrain(id);

        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 s; s < 5; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            cfg.epsPct = 0; // pure greedy -> action 5 whenever fire is legal
            cfg.raceEps = new uint8[](0);
            cfg.seed = 700 + s;
            cfg.nnTrainMask = 0x0F0; // the four strafe-fire columns only
            engine.runRace(address(this), ids, trk, cfg);
        }

        (, uint256[] memory afterW) = engine.getNNBrain(id);

        // W1 (words 0..71) and b1 (word 72) frozen
        for (uint256 i; i < 73; i++) assertEq(before[i], afterW[i], "W1/b1 frozen");
        // movement columns (0-3) and the JUMP column (8) frozen; column 5 moves
        bool fireChanged;
        for (uint256 j; j < HID; j++) {
            for (uint256 a; a < 4; a++) {
                assertEq(
                    lane(before, OFF9_W2 + j * 9 + a),
                    lane(afterW, OFF9_W2 + j * 9 + a),
                    "movement column frozen"
                );
            }
            assertEq(
                lane(before, OFF9_W2 + j * 9 + 8),
                lane(afterW, OFF9_W2 + j * 9 + 8),
                "JUMP column frozen"
            );
            if (lane(before, OFF9_W2 + j * 9 + 5) != lane(afterW, OFF9_W2 + j * 9 + 5)) {
                fireChanged = true;
            }
        }
        assertTrue(fireChanged, "the fired column must have trained");
    }

    // ------------------------------------------------- (d) STRAFE-FIRE physics

    /// crate one clear cell BELOW the shooter (along the initial down heading),
    /// with an open cell to the LEFT to strafe into.
    function strafeHitTrack() internal returns (uint256) {
        // S(1,1) heading down; fire (1,2).(1,3)C ; move LEFT to F(0,1)
        return tm.addTrack(3, 6, build(["###", "FS#", "#.#", "#C#", "###", "###"]));
    }

    /// a wall sits between the shooter and a (protected) crate down the line
    function strafeWallTrack() internal returns (uint256) {
        // fire down hits (1,2) wall immediately; the crate at (1,3) is safe
        return tm.addTrack(3, 6, build(["###", "FS#", "###", "#C#", "###", "###"]));
    }

    /// nothing to shoot along the heading
    function strafeEmptyTrack() internal returns (uint256) {
        return tm.addTrack(3, 6, build(["###", "FS#", "#.#", "#.#", "#.#", "###"]));
    }

    /// STRAFE: action 6 fires along the PRE-move heading (down) then moves LEFT.
    /// The crate below is destroyed AND the car moves perpendicular — proving the
    /// fire resolves along the OLD heading, concurrent with (not instead of) the
    /// move.
    function test_strafe_fire_along_premove_heading_while_moving_perpendicular() public {
        uint256 id = uint256(keccak256("strafe-hit"));
        installConstBrain(id, 6); // fire (heading) + move LEFT, heading starts down
        bytes memory pbp = race(strafeHitTrack(), id, 11);
        // tick 1 action nibble is the strafe-fire verb 6
        assertEq(uint8(pbp[1 * 3 + 2]) >> 4, 6, "tick 1 action is strafe-fire-left");
        // moved LEFT one cell (x 1 -> 0) — the move component happened
        assertEq(uint8(pbp[1 * 3]), 0, "car strafed left to x=0");
        assertEq(uint8(pbp[1 * 3 + 1]), 1, "same row (y=1)");
        // the crate BELOW (along the pre-move heading) was destroyed this tick
        assertEq(uint8(pbp[1 * 3 + 2]) & 8, 8, "fire smashed the crate below (bit3)");
        assertEq(smashCount(pbp), 1, "exactly one crate destroyed");
    }

    /// LEGALITY: a wall blocks the fire scan, so every fire verb is ILLEGAL and
    /// never chosen — even by a brain whose argmax WANTS to fire. The crate
    /// behind the wall survives and only movement actions appear in the replay.
    function test_fire_illegal_when_wall_blocks_scan() public {
        uint256 id = uint256(keccak256("strafe-wall"));
        installConstBrain(id, 6);
        bytes memory pbp = race(strafeWallTrack(), id, 22);
        assertEq(smashCount(pbp), 0, "a wall blocks the shot; the crate survives");
        for (uint256 t = 1; t < pbp.length / 3; t++) {
            assertLt(uint8(pbp[t * 3 + 2]) >> 4, 4, "illegal fire must never be chosen");
        }
    }

    /// LEGALITY: no crate in range = fire illegal — exploration/argmax never
    /// waste a tick on a pointless fire (the ShootingSim explore-dilution fix).
    function test_fire_illegal_without_crate_in_range() public {
        uint256 id = uint256(keccak256("strafe-empty"));
        installConstBrain(id, 6);
        bytes memory pbp = race(strafeEmptyTrack(), id, 33);
        assertEq(smashCount(pbp), 0, "nothing to smash");
        for (uint256 t = 1; t < pbp.length / 3; t++) {
            assertLt(uint8(pbp[t * 3 + 2]) >> 4, 4, "fire must be illegal on a crate-free line");
        }
    }

    // ------------------------------------------------ (d2) CONE-FIRE auto-aim

    /// CONE: a crate PERPENDICULAR to the heading is auto-aimed. Car faces down,
    /// the crate sits to the WEST at range 1; the fire verb (fire + move down)
    /// destroys it while the car moves down — the cone covers both
    /// perpendiculars, not just the heading axis.
    function test_cone_fire_hits_perpendicular_crate() public {
        uint256 id = uint256(keccak256("cone-perp"));
        installBrainWithFallback(id, 5, 1); // fire+down when legal, else down
        // C(0,1) S(1,1); corridor down (1,2),(1,3); F(1,4)
        uint256 trk = tm.addTrack(3, 6, build(["###", "CS#", "#.#", "#.#", "#F#", "###"]));
        bytes memory pbp = race(trk, id, 66);
        assertEq(uint8(pbp[1 * 3 + 2]) >> 4, 5, "tick 1 fires (perpendicular target)");
        assertEq(uint8(pbp[1 * 3 + 2]) & 8, 8, "perpendicular crate smashed");
        assertEq(uint8(pbp[1 * 3 + 1]), 2, "car moved down concurrently");
        assertEq(smashCount(pbp), 1, "exactly one smash");
    }

    /// CONE: BACKWARD IS EXCLUDED. The only crate sits directly BEHIND the
    /// heading (car faces down, crate above) — fire is illegal every tick, the
    /// car just drives to the finish and the crate survives.
    function test_cone_fire_excludes_backward() public {
        uint256 id = uint256(keccak256("cone-back"));
        installBrainWithFallback(id, 5, 1); // would fire if it ever became legal
        // C(1,1) above S(1,2); corridor down; F(1,4)
        uint256 trk = tm.addTrack(3, 6, build(["###", "#C#", "#S#", "#.#", "#F#", "###"]));
        bytes memory pbp = race(trk, id, 77);
        assertEq(smashCount(pbp), 0, "the crate behind must survive");
        for (uint256 t = 1; t < pbp.length / 3; t++) {
            assertLt(uint8(pbp[t * 3 + 2]) >> 4, 4, "fire illegal: only target is backward");
        }
        // the car still finished (deterministic down fallback)
        assertEq(uint8(pbp[(pbp.length / 3 - 1) * 3 + 2]) & 1, 1, "finished");
    }

    /// CONE tie-break: heading axis wins over a perpendicular at equal range.
    /// Two crates at range 1 — (1,2) on the heading axis (down), (0,1)
    /// perpendicular. Tick 1 must destroy the HEADING crate: the move-down is
    /// then blocked by that same (still-intact-this-tick) crate cell, which
    /// contact-smashes the SAME cell — so on tick 2 the perpendicular crate is
    /// STILL there and fire is legal again (nibble 5). Had the tie gone to the
    /// perpendicular crate, tick 1 would have cleared BOTH cells (fire kills
    /// (0,1), the blocked move contact-smashes (1,2)) and tick 2 would be a
    /// plain move (nibble 1) with only one smash flag in the replay.
    function test_cone_fire_tie_prefers_heading_axis() public {
        uint256 id = uint256(keccak256("cone-tie"));
        installBrainWithFallback(id, 5, 1);
        // C(0,1) S(1,1) / C(1,2) / F(1,3)
        uint256 trk = tm.addTrack(3, 6, build(["###", "CS#", "#C#", "#F#", "###", "###"]));
        bytes memory pbp = race(trk, id, 88);
        assertEq(uint8(pbp[1 * 3 + 2]) >> 4, 5, "tick 1 fires");
        assertEq(uint8(pbp[1 * 3 + 2]) & 8, 8, "tick 1 smashes (heading crate + blocked move)");
        assertEq(uint8(pbp[1 * 3]), 1, "move blocked by the heading crate cell");
        assertEq(uint8(pbp[1 * 3 + 1]), 1, "still at the start after tick 1");
        assertEq(uint8(pbp[2 * 3 + 2]) >> 4, 5, "tick 2 fires again: perpendicular crate remains");
        assertEq(smashCount(pbp), 2, "both crates die across two fire ticks, not one");
    }

    // --------------------------------------------------------------- (e) JUMP

    /// HURDLE at the intermediate cell, the FINISH at the 2-cell landing
    /// (landing on F ends the race at once, keeping the physics assertion clean
    /// of the post-jump ticks). Owner 2026-09-05: jump crosses HURDLES ONLY.
    function jumpHopTrack() internal returns (uint256) {
        // S(1,1) -> over H(1,2) -> land F(1,3). Validates ONLY via the BFS jump
        // edge (the hurdle is non-enterable), so addTrack succeeding here also
        // covers the jump-edge reachability path.
        return tm.addTrack(3, 6, build(["###", "#S#", "#H#", "#F#", "#.#", "###"]));
    }

    /// wall at the 2-cell destination -> the jump is illegal
    function jumpWallTrack() internal returns (uint256) {
        // S(1,1), F(2,1); intermediate (1,2) is road and dest (1,3) is a wall;
        // no hurdle anywhere => jump illegal at every cell
        return tm.addTrack(3, 6, build(["###", "#SF", "#.#", "###", "###", "###"]));
    }

    function test_jump_hops_hurdle_to_road_destination() public {
        uint256 id = uint256(keccak256("jump-hop"));
        installConstBrain(id, 8); // always JUMP, heading down (jump never turns)
        bytes memory pbp = race(jumpHopTrack(), id, 44);
        assertEq(uint8(pbp[1 * 3 + 2]) >> 4, 8, "tick 1 action is JUMP");
        assertEq(uint8(pbp[1 * 3]), 1, "landed x");
        assertEq(uint8(pbp[1 * 3 + 1]), 3, "hopped 2 cells to y=3 (the finish)");
        assertEq(uint8(pbp[1 * 3 + 2]) & 1, 1, "landing on F finishes");
        assertEq(uint8(pbp[1 * 3 + 2]) & 4, 0, "a successful hop is not a wall bounce");
        for (uint256 t; t < pbp.length / 3; t++) {
            assertFalse(uint8(pbp[t * 3]) == 1 && uint8(pbp[t * 3 + 1]) == 2, "never on the hurdle cell");
            assertEq(uint8(pbp[t * 3 + 2]) & 8, 0, "a jump never smashes anything");
        }
    }

    /// LEGALITY: jump is the HURDLE verb. A road intermediate with a wall
    /// landing (track 1) and a CRATE intermediate (track 2 — the pre-ruling
    /// hop-over-crate is now out) are both illegal: never chosen.
    function test_jump_legal_only_over_hurdles() public {
        uint256 id = uint256(keccak256("jump-wall"));
        installConstBrain(id, 8);
        bytes memory pbp = race(jumpWallTrack(), id, 55);
        for (uint256 t = 1; t < pbp.length / 3; t++) {
            assertTrue(uint8(pbp[t * 3 + 2]) >> 4 != 8, "no-hurdle jump must never be chosen");
        }
        // crate intermediate: the car must contact-smash through, never jump
        uint256 id2 = uint256(keccak256("jump-crate"));
        installBrainWithFallback(id2, 8, 1); // jump if ever legal, else move down
        uint256 trk2 = tm.addTrack(3, 6, build(["###", "#S#", "#C#", "#F#", "#.#", "###"]));
        bytes memory pbp2 = race(trk2, id2, 56);
        bool smashed;
        for (uint256 t = 1; t < pbp2.length / 3; t++) {
            assertTrue(uint8(pbp2[t * 3 + 2]) >> 4 != 8, "crate intermediate: jump illegal");
            if (uint8(pbp2[t * 3 + 2]) & 8 != 0) smashed = true;
        }
        assertTrue(smashed, "the car got through by contact-smash, not by jumping");
    }

    /// A JUMP-REQUIRED track (the only route crosses a hurdle line) VALIDATES —
    /// that's the point of the BFS jump edges — and a kind-3 pet with a trained
    /// jump column finishes it, while a movement-only tabular pet cannot (the
    /// hurdle bounces every approach; it never reaches the finish).
    function test_jump_required_track_validates_kind3_passes_tabular_cannot() public {
        // S(1,1) / H(1,2) / F(1,3): no walkable route at all
        uint256 trk = tm.addTrack(3, 6, build(["###", "#S#", "#H#", "#F#", "###", "###"]));
        (,, uint16 fastest,,,) = tm.getTrack(trk);
        assertEq(fastest, 1, "par 1: a single jump crosses the hurdle");

        // kind-3 pet with a (hand-)trained jump column: one jump, done
        uint256 jumper = uint256(keccak256("hurdle-jumper"));
        installConstBrain(jumper, 8);
        bytes memory pbp = race(trk, jumper, 91);
        assertEq(uint8(pbp[1 * 3 + 2]) >> 4, 8, "jumps the hurdle");
        assertEq(uint8(pbp[1 * 3 + 2]) & 1, 1, "finishes at once");

        // movement-only tabular pet: bounces forever, never finishes
        uint256 walker = uint256(keccak256("hurdle-walker"));
        uint256[] memory ids = new uint256[](1);
        ids[0] = walker;
        QRaceEngine.RaceCfg memory cfg;
        cfg.seed = 92;
        cfg.raceEps = new uint8[](1);
        cfg.raceEps[0] = 50; // even heavy exploration cannot cross a hurdle
        (, bool finished,) = engine.runRace(address(this), ids, trk, cfg);
        assertFalse(finished, "a movement-only pet cannot cross a jump-required track");
    }

    /// REGRESSION PIN: a hurdle-free track's BFS output (par + full progress
    /// map) is byte-identical to the pre-hurdle values — the jump-edge branch
    /// keys strictly off the 0xE0 byte, which no existing track contains. The
    /// expected bytes are the hand-derived pre-change values for this corridor.
    function test_hurdle_free_progress_map_unchanged() public {
        // ["###","#F#","#.#","#.#","#S#","###"]: F(1,1) d0, (1,2) d1, (1,3) d2,
        // S(1,4) d3 => par 3; progress = par - d on the corridor, 0 elsewhere.
        uint256 trk = tm.addTrack(3, 6, build(["###", "#F#", "#.#", "#.#", "#S#", "###"]));
        (,, uint16 fastest,, bytes memory prog,) = tm.getTrack(trk);
        assertEq(fastest, 3, "par unchanged");
        bytes memory expected = new bytes(18);
        expected[4] = bytes1(uint8(3));  // F(1,1)
        expected[7] = bytes1(uint8(2));  // (1,2)
        expected[10] = bytes1(uint8(1)); // (1,3)
        // S(1,4) progress 0; walls 0
        assertEq(keccak256(prog), keccak256(expected), "progress map byte-identical");
    }

    /// A hurdle observes as a WALL (flag 0) in the canonical stateHash, exactly
    /// like an intact crate; road baseline reads Normal (4).
    function test_hurdle_observes_as_wall() public {
        uint256 ht = tm.addTrack(3, 6, build(["###", "#S#", "#H#", "#F#", "###", "###"]));
        (uint8 w, uint8 h,, bytes memory tiles,,) = tm.getTrack(ht);
        QRaceEngine.Trk memory a =
            QRaceEngine.Trk(w, h, 0, tiles, new bytes(0), new bytes(0), new bytes(0));
        uint32 key = engine.stateHash(a, 1, 1, 1); // observer on S, dir 1 = down
        assertEq((key >> 4) & 0xF, 0, "hurdle below must read as wall");
    }

    // ------------------------------------------------------ (f) legality lock

    /// THE ShootingSim REGRESSION BAR (2026-09-05): on a crate-free track a
    /// kind-3 pet's behavior IS its movement policy.
    ///   part 1: a freshly promoted child's greedy trajectory on ROOKIE is
    ///           identical to its kind-2 parent's (fire illegal everywhere on a
    ///           crate-free track; jump/fire columns zero);
    ///   part 2: after masked fire-column training (0x0F0) on a crate track, the
    ///           child's ROOKIE replay is BYTE-IDENTICAL to before — trained
    ///           fire columns are excluded from both the argmax and the
    ///           quantization span, so they cannot misroute plain-track racing.
    function test_promoted_child_plain_track_behavior_locked() public {
        uint256 pet = uint256(keccak256("lock-pet"));
        uint256 rk = addRookie();
        uint256 crates = crateCorridorDown();

        engine.setBrainKind(pet, 2, 777);
        uint256[] memory ids = new uint256[](1);
        ids[0] = pet;
        for (uint32 s; s < 80; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            cfg.epsPct = 60;
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.seed = 8000 + s * 137;
            engine.runRace(address(this), ids, rk, cfg);
        }

        // parent trajectory, then PROMOTE THE SAME ID (kind 2 -> kind 3 in
        // place). Same id => same per-tick tie-break seed stream, so the
        // comparison isolates the design guarantee (identical argmax sets)
        // from car-id seed noise.
        bytes memory pPbp = race(rk, pet, 2026);
        engine.promoteBrain(pet, pet, 31337);
        (uint8 k3,) = engine.getNNBrain(pet);
        assertEq(k3, 3, "pet promoted in place to kind 3");

        // part 1: the promoted pet's greedy trajectory coincides with its own
        // kind-2 run (positions per tick + race length)
        bytes memory cPbp = race(rk, pet, 2026);
        assertEq(cPbp.length, pPbp.length, "same race length");
        for (uint256 t; t < pPbp.length / 3; t++) {
            assertEq(uint8(cPbp[t * 3]), uint8(pPbp[t * 3]), "x matches parent");
            assertEq(uint8(cPbp[t * 3 + 1]), uint8(pPbp[t * 3 + 1]), "y matches parent");
        }

        // part 2: masked fire training on crates must not touch plain behavior
        for (uint32 s; s < 20; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            cfg.epsPct = 30; // explore: fire draws concentrate where crates are legal
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.seed = 60_000 + s * 137;
            cfg.nnTrainMask = 0x0F0;
            engine.runRace(address(this), ids, crates, cfg);
        }
        bytes memory cPbp2 = race(rk, pet, 2026);
        assertEq(
            keccak256(cPbp2), keccak256(cPbp),
            "fire-column training must not change plain-track behavior (byte-identical replay)"
        );
    }

    // ---------------------------------------------- (f2) jump credit regression

    /// REGRESSION (JumpSim root cause, 2026-09-05): masked training must credit
    /// a JUMP for ITS OWN transition. Kinds 0/1/2 pay step i for step i-1's
    /// move (ported Rust pairing; histTile is the PRE-move tile) and stamp the
    /// FINAL tick's hitWall on every step (P1). Under a column mask that
    /// starves/poisons a relocating verb: the jump's own +progress lands on the
    /// NEXT (masked-out) step and is discarded.
    /// Deterministic repro: a pet whose greedy policy jumps the hurdle at STEP
    /// 0 (S sits directly above it) and finishes in 2 steps. Under the OLD
    /// pairing the jump step's reward used the i==0 final-tile quirk — a
    /// NEGATIVE progress delta (start tile vs finish tile) — so mask-0x100
    /// training drove the jump column DOWN until the pet stopped jumping and
    /// DNF'd. With aligned credit the jump earns its own positive delta and the
    /// value grows instead.
    function test_masked_jump_training_credits_the_jump_itself() public {
        // S(1,1) / H(1,2) / (1,3) road / F(1,4): greedy = jump at tick 1 (over
        // the hurdle), then down onto F. Par 2 via the BFS jump edge.
        uint256 trk = tm.addTrack(3, 6, build(["###", "#S#", "#H#", "#.#", "#F#", "###"]));
        uint256 id = uint256(keccak256("jump-credit"));
        engine.setBrainKind(id, 3, 1);
        // Hand brain: state-independent (W1=0), b1=8.0 so h=2048/unit; jump
        // column dominant (qu[8]=2048), movement-down backup (qu[1]=1024).
        uint256[] memory w = new uint256[](MLP9_WORDS);
        for (uint256 j; j < HID; j++) {
            poke(w, OFF9_B1 + j, 8 * SUB);
            poke(w, OFF9_W2 + j * OUT9 + 8, 8 * SUB);
            poke(w, OFF9_W2 + j * OUT9 + 1, 4 * SUB);
        }
        engine.setNNBrainWeights(id, w);

        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 s; s < 12; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            cfg.epsPct = 0; // pure greedy: the trajectory is fully scripted
            cfg.raceEps = new uint8[](0);
            cfg.seed = 500 + s;
            cfg.alphaPpm = 1_000_000;
            cfg.nnTrainMask = 0x100; // jump column only
            engine.runRace(address(this), ids, trk, cfg);
        }

        // the jump value must have GROWN (old pairing: driven negative)
        (, uint256[] memory tw) = engine.getNNBrain(id);
        int256 quJump;
        for (uint256 j; j < HID; j++) {
            quJump += lane(tw, OFF9_W2 + j * OUT9 + 8) * lane(tw, OFF9_B1 + j);
        }
        quJump = quJump >> 15;
        assertGt(quJump, 3000, "aligned credit must grow the jump value (old pairing drove it negative)");

        QRaceEngine.RaceCfg memory ev;
        ev.seed = 999;
        ev.raceEps = new uint8[](0);
        (, bool finished, uint16 steps) = engine.runRace(address(this), ids, trk, ev);
        assertTrue(finished, "the pet must still jump greedily after masked training");
        assertEq(steps, 2, "jump + one down = par");
    }

    // ------------------------------------------------- (f3) cone-crate senses

    /// helper: one greedy masked training race with verb senses on
    function trainOnce(uint256 id, uint256 trk, uint32 seed) internal {
        trainOnceMask(id, trk, seed, 0x0F0);
    }

    function trainOnceMask(uint256 id, uint256 trk, uint32 seed, uint16 mask) internal {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        QRaceEngine.RaceCfg memory cfg;
        cfg.training = true;
        cfg.epsPct = 0;
        cfg.raceEps = new uint8[](0);
        cfg.seed = seed;
        cfg.nnExtInputs = true; // verb senses gate on this
        cfg.nnTrainMask = mask;
        engine.runRace(address(this), ids, trk, cfg);
    }

    /// which W1 rows changed, restricted to a column range [lo,hi]; also count
    /// changed params anywhere in W1 OUTSIDE [28,30]
    function w1RowChanged(uint256[] memory a, uint256[] memory b, uint256 col)
        internal pure returns (bool changed)
    {
        for (uint256 j; j < HID; j++) {
            if (lane(a, col * HID + j) != lane(b, col * HID + j)) return true;
        }
    }

    /// S2.2 (2026-09-05): the cone-fire target RANGE is in the pet's input —
    /// masked training changes EXACTLY the W1 row of the column matching the
    /// range of the crate it fired at (col 28 = range 1, 29 = 2, 30 = 3), the
    /// masked fire W2 column, and NOTHING else. Range discrimination per track.
    function test_cone_sense_range_discrimination() public {
        // range 1: crate adjacent below S
        uint256 t1 = tm.addTrack(3, 6, build(["###", "#S#", "#C#", "#F#", "###", "###"]));
        // range 2: one road cell between (crateCorridorDown)
        uint256 t2 = crateCorridorDown();
        // range 3: two road cells between
        uint256 t3 = tm.addTrack(3, 7, build7(["###", "#S#", "#.#", "#.#", "#C#", "#F#", "###"]));
        uint256[3] memory trks = [t1, t2, t3];
        for (uint256 r; r < 3; r++) {
            uint256 id = uint256(keccak256(abi.encodePacked("cone-sense", r)));
            installConstBrain(id, 5); // fire+down whenever fire is legal
            (, uint256[] memory before) = engine.getNNBrain(id);
            trainOnce(id, trks[r], uint32(3000 + r));
            (, uint256[] memory afterW) = engine.getNNBrain(id);
            for (uint256 c = 28; c <= 30; c++) {
                bool expectChange = (c - 28) == r; // col 28+r for range r+1
                assertEq(
                    w1RowChanged(before, afterW, c), expectChange,
                    "exactly the range-matched sense row must train"
                );
            }
            // every other W1 column row byte-identical (incl. all flag cols)
            for (uint256 c; c < 72; c++) {
                if (c >= 28 && c <= 30) continue;
                assertFalse(w1RowChanged(before, afterW, c), "non-verb W1 row frozen");
            }
            // W2: only the fired column (5) moved; b1/b2 frozen
            assertEq(before[72], afterW[72], "b1 frozen");
            bool fireChanged;
            for (uint256 j; j < HID; j++) {
                for (uint256 a; a < OUT9; a++) {
                    uint256 p = OFF9_W2 + j * OUT9 + a;
                    if (a == 5) {
                        if (lane(before, p) != lane(afterW, p)) fireChanged = true;
                    } else {
                        assertEq(lane(before, p), lane(afterW, p), "non-fired W2 column frozen");
                    }
                }
            }
            assertTrue(fireChanged, "the fired column trained");
        }
    }

    /// A wall between shooter and crate: no cone target -> the sense columns
    /// never activate, fire is illegal, no masked step ever happens — the brain
    /// is BYTE-IDENTICAL after a masked training race.
    function test_cone_sense_wall_blocked_no_training() public {
        uint256 id = uint256(keccak256("cone-wall"));
        installConstBrain(id, 5);
        (, uint256[] memory before) = engine.getNNBrain(id);
        trainOnce(id, strafeWallTrack(), 3100);
        (, uint256[] memory afterW) = engine.getNNBrain(id);
        for (uint256 i; i < before.length; i++) {
            assertEq(before[i], afterW[i], "wall-blocked cone: nothing may train");
        }
    }

    /// REALM tracks: the ext plane keeps owning columns 28-35 — the engine must
    /// NOT inject cone-crate senses there. Same crate geometry as the range-2
    /// canonical track, but registered as a realm with an all-zero ext plane:
    /// the fire verb still works (legality/resolution are sense-independent),
    /// so its W2 column trains, but NO W1 row changes (cols 28-30 stay inert —
    /// the zero plane never activates them).
    function test_cone_sense_realm_tracks_unowned() public {
        bytes memory tiles = build(["###", "#S#", "#.#", "#C#", "#F#", "###"]);
        uint256 realm = tm.addRealmTrack(3, 6, tiles, new bytes(36));
        uint256 id = uint256(keccak256("cone-realm"));
        installConstBrain(id, 5);
        (, uint256[] memory before) = engine.getNNBrain(id);
        trainOnce(id, realm, 3200);
        (, uint256[] memory afterW) = engine.getNNBrain(id);
        // whole W1 (words 0..71) + b1 (word 72) byte-identical
        for (uint256 w; w < 73; w++) {
            assertEq(before[w], afterW[w], "realm: no engine sense injection into W1");
        }
        bool fireChanged;
        for (uint256 j; j < HID; j++) {
            if (lane(before, OFF9_W2 + j * OUT9 + 5) != lane(afterW, OFF9_W2 + j * OUT9 + 5)) {
                fireChanged = true;
            }
        }
        assertTrue(fireChanged, "fire still trains on realms (senses just differ)");
    }

    // ------------------------------------------------ (f4) hurdle-ahead sense

    /// S2.3 (2026-09-05): jump had fire's old blindness — hurdles observe as
    /// generic WALL, so the jump column could not identify the jumpable state.
    /// Col 31 = hurdle at range 1 along heading (the jump-legality intermediate
    /// condition), col 32 = hurdle at range 2 (approach warning). A masked-0x100
    /// greedy jump race trains EXACTLY the col-31 W1 row + the jump W2 column.
    function test_hurdle_sense_row_trains_on_jump() public {
        // S(1,1) / H(1,2) / F(1,3): jump at tick 1 with col 31 active
        uint256 trk = tm.addTrack(3, 6, build(["###", "#S#", "#H#", "#F#", "###", "###"]));
        uint256 id = uint256(keccak256("hurdle-sense"));
        installConstBrain(id, 8); // jump whenever legal
        (, uint256[] memory before) = engine.getNNBrain(id);
        trainOnceMask(id, trk, 3300, 0x100);
        (, uint256[] memory afterW) = engine.getNNBrain(id);
        assertTrue(w1RowChanged(before, afterW, 31), "hurdle-ahead row (col 31) must train");
        for (uint256 c; c < 72; c++) {
            if (c == 31) continue;
            assertFalse(w1RowChanged(before, afterW, c), "only the col-31 row may change");
        }
        // W2: only the jump column moved; b1 frozen
        assertEq(before[72], afterW[72], "b1 frozen");
        bool jumpChanged;
        for (uint256 j; j < HID; j++) {
            for (uint256 a; a < OUT9; a++) {
                uint256 p = OFF9_W2 + j * OUT9 + a;
                if (a == 8) {
                    if (lane(before, p) != lane(afterW, p)) jumpChanged = true;
                } else {
                    assertEq(lane(before, p), lane(afterW, p), "non-jump W2 column frozen");
                }
            }
        }
        assertTrue(jumpChanged, "the jump column trained");
    }

    /// The range-2 approach sense (col 32): a masked FIRE step taken where a
    /// crate sits at range 1 (col 28) and a hurdle at range 2 (col 32) trains
    /// both of those rows and no other W1 row.
    function test_hurdle_sense_range2_approach() public {
        // S(1,1) / C(1,2) / H(1,3) / F(1,4): at S the cone target is the crate
        // (range 1) and the hurdle sits at range 2. Validates via the BFS jump
        // edge over (1,3).
        uint256 trk = tm.addTrack(3, 6, build(["###", "#S#", "#C#", "#H#", "#F#", "###"]));
        uint256 id = uint256(keccak256("hurdle-approach"));
        installConstBrain(id, 5); // fire+down whenever fire is legal
        (, uint256[] memory before) = engine.getNNBrain(id);
        trainOnceMask(id, trk, 3400, 0x0F0);
        (, uint256[] memory afterW) = engine.getNNBrain(id);
        assertTrue(w1RowChanged(before, afterW, 28), "crate-range-1 row trains");
        assertTrue(w1RowChanged(before, afterW, 32), "hurdle-range-2 row trains");
        for (uint256 c; c < 72; c++) {
            if (c == 28 || c == 32) continue;
            assertFalse(w1RowChanged(before, afterW, c), "all other W1 rows frozen");
        }
    }

    /// Realms stay unowned by the hurdle sense too: same hurdle-gate geometry
    /// as a zero-plane realm — jump still works (legality reads tiles, not
    /// senses) and trains its W2 column, but W1 is byte-identical.
    function test_hurdle_sense_realm_tracks_unowned() public {
        bytes memory tiles = build(["###", "#S#", "#H#", "#F#", "###", "###"]);
        uint256 realm = tm.addRealmTrack(3, 6, tiles, new bytes(36));
        uint256 id = uint256(keccak256("hurdle-realm"));
        installConstBrain(id, 8);
        (, uint256[] memory before) = engine.getNNBrain(id);
        trainOnceMask(id, realm, 3500, 0x100);
        (, uint256[] memory afterW) = engine.getNNBrain(id);
        for (uint256 w; w < 73; w++) {
            assertEq(before[w], afterW[w], "realm: no hurdle-sense injection into W1");
        }
        bool jumpChanged;
        for (uint256 j; j < HID; j++) {
            if (lane(before, OFF9_W2 + j * OUT9 + 8) != lane(afterW, OFF9_W2 + j * OUT9 + 8)) {
                jumpChanged = true;
            }
        }
        assertTrue(jumpChanged, "jump still trains on realms (senses just differ)");
    }

    // -------------------------------------------------------- (g) integration

    /// 1-wide corridor whose only route runs UP through a crate (mirrors
    /// Crates.t.sol crateCorridor): forces a real learning path.
    function crateCorridor() internal returns (uint256) {
        return tm.addTrack(3, 6, build(["###", "#F#", "#.#", "#C#", "#S#", "###"]));
    }

    /// DESCENDING variant: the crate lies along the initial down heading with a
    /// clear cell between, so fire is LEGAL from the start line (used by the
    /// mask test and the legality-lock fire-training phase).
    function crateCorridorDown() internal returns (uint256) {
        return tm.addTrack(3, 6, build(["###", "#S#", "#.#", "#C#", "#F#", "###"]));
    }

    /// A fresh kind-3 pet (movement random, fire/JUMP columns zero) trains on a
    /// crate track end-to-end: no revert through the 9-action choose/tick/TD
    /// path, and it completes the corridor at least once.
    function test_kind3_pet_completes_training_race_on_crate_track() public {
        uint256 id = uint256(keccak256("kind3-trainee"));
        uint256 trk = crateCorridor();
        engine.setBrainKind(id, 3, 4242);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;

        bool everFinished;
        for (uint32 s; s < 40 && !everFinished; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            cfg.epsPct = 50;
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.seed = 90_000 + s * 137;
            (, bool finished,) = engine.runRace(address(this), ids, trk, cfg);
            if (finished) everFinished = true;
        }
        assertTrue(everFinished, "a fresh kind-3 pet must complete a crate corridor");
    }
}
