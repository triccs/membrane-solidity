// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {QBrainLib} from "../src/QBrainLib.sol";
import {TrackData} from "../script/TrackData.sol";
import {ReplayLog} from "./ReplayLog.sol";

/// P3 STAGE 2 (research/p3-staging.md S2): brain kind 3 — an OUT=9 COMPOSITE-verb
/// MLP (actions 0-3 move d; 4-7 STRAFE-FIRE = fire along the pre-move heading THEN
/// move d=a-4; 8 = JUMP along heading), the PROMOTE op, and the per-action-column
/// nnTrainMask. Covers, in order:
///   (a) forwardMLP9 kernel parity on a hand-set weight pattern;
///   (b) PROMOTE preserves movement q (hence argmax) EXACTLY, new columns zero;
///   (c) nnTrainMask 0x0F0 trains only fire columns, W1/movement/JUMP frozen;
///   (d) STRAFE-FIRE resolves along the PRE-move heading while moving perpendicular
///       (fire down + move left), blocked by walls, and wasted (but not lost) when
///       empty;
///   (e) JUMP hops a blocker to a road destination and bounces on a wall;
///   (f) a fresh kind-3 pet completes a training race on a crate track.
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

    function ch(bytes1 c) internal pure returns (uint8 v) {
        if (c == "#") v = 0x11; else if (c == ".") v = 0x10;
        else if (c == "S") v = 0x18; else if (c == "F") v = 0x14;
        else if (c == "C") v = CRATE;
        else v = 0x00;
    }

    function build(string[6] memory rows) internal pure returns (bytes memory t) {
        t = new bytes(18);
        for (uint256 y; y < 6; y++) {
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
    /// column (8) stay byte-identical, while the fired column changes.
    function test_nnTrainMask_fire_only_freezes_the_rest() public {
        uint256 id = uint256(keccak256("mask-car"));
        uint256 trk = crateCorridor();
        installConstBrain(id, 5); // always action 5 = fire (down) + move down

        (, uint256[] memory before) = engine.getNNBrain(id);

        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 s; s < 5; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            cfg.epsPct = 0; // pure greedy -> every action is 5 (a strafe-fire verb)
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

    function test_strafe_fire_blocked_by_wall() public {
        uint256 id = uint256(keccak256("strafe-wall"));
        installConstBrain(id, 6);
        bytes memory pbp = race(strafeWallTrack(), id, 22);
        assertEq(smashCount(pbp), 0, "a wall blocks the shot; the crate survives");
    }

    function test_strafe_fire_wasted_but_move_still_happens() public {
        uint256 id = uint256(keccak256("strafe-empty"));
        installConstBrain(id, 6);
        bytes memory pbp = race(strafeEmptyTrack(), id, 33);
        assertEq(smashCount(pbp), 0, "no crate in range -> nothing smashed");
        // the move still happened (firing is never a lost tick): car strafed left
        assertEq(uint8(pbp[1 * 3 + 2]) >> 4, 6, "tick 1 action is strafe-fire-left");
        assertEq(uint8(pbp[1 * 3]), 0, "wasted fire still moves the car left");
    }

    // --------------------------------------------------------------- (e) JUMP

    /// crate blocker at the intermediate cell, road at the 2-cell destination
    function jumpHopTrack() internal returns (uint256) {
        // S(1,1) -> over C(1,2) -> land (1,3) road, F(1,4)
        return tm.addTrack(3, 6, build(["###", "#S#", "#C#", "#.#", "#F#", "###"]));
    }

    /// wall at the 2-cell destination -> the jump bounces
    function jumpWallTrack() internal returns (uint256) {
        // S(1,1), F(2,1); dest (1,3) is a wall
        return tm.addTrack(3, 6, build(["###", "#SF", "#.#", "###", "###", "###"]));
    }

    function test_jump_hops_blocker_to_road_destination() public {
        uint256 id = uint256(keccak256("jump-hop"));
        installConstBrain(id, 8); // always JUMP, heading down (jump never turns)
        bytes memory pbp = race(jumpHopTrack(), id, 44);
        assertEq(uint8(pbp[1 * 3 + 2]) >> 4, 8, "tick 1 action is JUMP");
        assertEq(uint8(pbp[1 * 3]), 1, "landed x");
        assertEq(uint8(pbp[1 * 3 + 1]), 3, "hopped 2 cells to y=3");
        assertEq(uint8(pbp[1 * 3 + 2]) & 8, 0, "hopped crate is not smashed");
        assertEq(uint8(pbp[1 * 3 + 2]) & 4, 0, "a successful hop is not a wall bounce");
        for (uint256 t; t < pbp.length / 3; t++) {
            assertFalse(uint8(pbp[t * 3]) == 1 && uint8(pbp[t * 3 + 1]) == 2, "never on the hopped cell");
            assertEq(uint8(pbp[t * 3 + 2]) & 8, 0, "no crate ever smashed by a jump");
        }
    }

    function test_jump_bounces_on_wall_destination() public {
        uint256 id = uint256(keccak256("jump-wall"));
        installConstBrain(id, 8);
        bytes memory pbp = race(jumpWallTrack(), id, 55);
        assertEq(uint8(pbp[1 * 3 + 2]) >> 4, 8, "tick 1 action is JUMP");
        assertEq(uint8(pbp[1 * 3]), 1, "x unchanged (bounce)");
        assertEq(uint8(pbp[1 * 3 + 1]), 1, "y unchanged (bounce)");
        assertEq(uint8(pbp[1 * 3 + 2]) & 4, 4, "a wall-destination jump bounces (hitWall)");
    }

    // -------------------------------------------------------- (f) integration

    /// 1-wide corridor whose only route runs UP through a crate (mirrors
    /// Crates.t.sol crateCorridor): forces a real learning path.
    function crateCorridor() internal returns (uint256) {
        return tm.addTrack(3, 6, build(["###", "#F#", "#.#", "#C#", "#S#", "###"]));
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
