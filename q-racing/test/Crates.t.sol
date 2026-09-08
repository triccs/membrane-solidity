// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {ReplayLog} from "./ReplayLog.sol";

/// P2 crates, stage 1 (research/p3-staging.md): contact-smashable obstacle
/// tiles. Tile byte 0xF0 (all flag bits clear, unused speed nibble 0xF).
/// Semantics under test:
///   - addTrack accepts crates anywhere road is; the reachability BFS treats
///     an (intact) crate as PASSABLE — smashable => reachable — so a track
///     whose ONLY start->finish route runs through a crate is valid.
///   - An INTACT crate observes as a WALL (flag 0) in the canonical
///     stateHash; once smashed it is speed-1 road.
///   - Moving INTO an intact crate blocks the move for that tick (car stays
///     put, replay flag bit3 = crateSmash, NOT hitWall) and smashes the
///     crate; the next entry passes.
///   - The intact/smashed state is RACE-LOCAL (Sim memory overlay): crates
///     reset between races and the storage tile grid is never touched.
///   - calcNewPos checks only the DESTINATION cell, so a speed>=2 move whose
///     INTERMEDIATE cell is a crate hops it without smashing (the latent
///     wall-cross behaviour, preserved exactly).
contract CratesTest is Test {
    TrackManager tm;
    QRaceEngine engine;

    uint8 constant CRATE = 0xF0;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
    }

    function ch(bytes1 c) internal pure returns (uint8 v) {
        if (c == "#") v = 0x11; else if (c == ".") v = 0x10;
        else if (c == "S") v = 0x18; else if (c == "F") v = 0x14;
        else if (c == "C") v = CRATE;
        else if (c == "2") v = 0x28; // start on a speed-2 tile
        else v = 0x00;
    }

    function build(string[6] memory rows) internal pure returns (bytes memory t) {
        t = new bytes(18);
        for (uint256 y; y < 6; y++) {
            bytes memory b = bytes(rows[y]);
            for (uint256 x; x < 3; x++) t[y * 3 + x] = bytes1(ch(b[x]));
        }
    }

    /// 1-wide corridor whose ONLY route to the finish runs through a crate.
    ///   y: 0 ###   1 #F#   2 #.#   3 #C#   4 #S#   5 ###
    function crateCorridor() internal returns (uint256 id) {
        return tm.addTrack(3, 6, build(["###", "#F#", "#.#", "#C#", "#S#", "###"]));
    }

    /// Same geometry, crate replaced by road (observation baseline).
    function roadCorridor() internal returns (uint256 id) {
        return tm.addTrack(3, 6, build(["###", "#F#", "#.#", "#.#", "#S#", "###"]));
    }

    /// Speed-2 hop: start tile has speed nibble 2, the crate is the
    /// INTERMEDIATE cell of the 2-cell up-move, the finish is the destination.
    ///   y: 0 ###   1 #F#   2 #C#   3 #2#   4 ###   5 ### (pad row, walls)
    function hopTrack() internal returns (uint256 id) {
        return tm.addTrack(3, 6, build(["###", "#F#", "#C#", "#2#", "###", "###"]));
    }

    function soloCfg(uint32 seed) internal pure returns (QRaceEngine.RaceCfg memory cfg) {
        cfg.seed = seed;
        // 30% exploration nerve: a pure-greedy fresh brain can cache a wall-
        // bounce argmax and deadlock in a 1-wide corridor (the state never
        // changes on a bounce). Epsilon keeps the walk seed-DETERMINISTIC while
        // guaranteeing the corridor is traversed within the tick budget.
        cfg.raceEps = new uint8[](1);
        cfg.raceEps[0] = 30;
    }

    function race(uint256 track, uint32 seed)
        internal
        returns (bool finished, bytes memory pbp)
    {
        uint256[] memory ids = new uint256[](1);
        ids[0] = uint256(keccak256("crate-car"));
        vm.recordLogs();
        (, finished,) = engine.runRace(address(this), ids, track, soloCfg(seed));
        (,, pbp,) = ReplayLog.last(vm.getRecordedLogs());
    }

    // ------------------------------------------------------ BFS / validation

    /// addTrack accepts a track whose only start->finish path crosses a crate
    /// (crate passable in the BFS), and the distance counts the crate cell as
    /// road: S(1,4) -> C(1,3) -> .(1,2) -> F(1,1) = par 3.
    function test_bfs_crate_is_passable_and_counts_as_road() public {
        uint256 id = crateCorridor(); // must not revert "start unreachable"
        (,, uint16 fastest,,,) = tm.getTrack(id);
        assertEq(fastest, 3, "par must run straight through the crate");
    }

    // --------------------------------------------------------- observation

    /// The canonical stateHash shows an INTACT crate exactly as a WALL
    /// (flag 0) where the same cell as road reads Normal (flag 4).
    function test_intact_crate_observes_as_wall() public {
        uint256 cid = crateCorridor();
        uint256 rid = roadCorridor();
        (uint8 w, uint8 h,, bytes memory ct,,) = tm.getTrack(cid);
        (,,, bytes memory rt,,) = tm.getTrack(rid);
        QRaceEngine.Trk memory a = QRaceEngine.Trk(w, h, 0, ct, new bytes(0), new bytes(0), new bytes(0));
        QRaceEngine.Trk memory b = QRaceEngine.Trk(w, h, 0, rt, new bytes(0), new bytes(0), new bytes(0));
        // observer on S(1,4), speed 1: direction 0 (up) looks at (1,3)
        uint32 ka = engine.stateHash(a, 1, 4, 1);
        uint32 kb = engine.stateHash(b, 1, 4, 1);
        assertEq(ka & 0xF, 0, "intact crate must read as wall");
        assertEq(kb & 0xF, 4, "road baseline reads Normal");
        // the other three directions are identical walls in both tracks
        assertEq(ka >> 4, kb >> 4, "only the crate direction may differ");
    }

    // ------------------------------------------------- smash-through physics

    /// Smashing costs exactly one blocked tick (bit3, no move, NO hitWall),
    /// then the cell is road and the car passes through to the finish.
    function test_smash_through_costs_one_tick_then_passes() public {
        uint256 id = crateCorridor();
        (bool finished, bytes memory pbp) = race(id, 4242);
        assertTrue(finished, "car must finish through the smashed crate");

        uint256 snaps = pbp.length / 3;
        uint256 smashes;
        bool stoodOnCrateCell;
        for (uint256 t = 1; t < snaps; t++) {
            uint8 flags = uint8(pbp[t * 3 + 2]);
            uint8 x = uint8(pbp[t * 3]);
            uint8 y = uint8(pbp[t * 3 + 1]);
            if (flags & 8 != 0) {
                smashes++;
                // blocked this tick: same cell as the previous snapshot
                assertEq(x, uint8(pbp[(t - 1) * 3]), "smash tick must not move (x)");
                assertEq(y, uint8(pbp[(t - 1) * 3 + 1]), "smash tick must not move (y)");
                assertEq(flags & 4, 0, "a crate smash is not a wall hit");
            }
            if (x == 1 && y == 3) stoodOnCrateCell = true;
        }
        assertEq(smashes, 1, "the single crate is smashed exactly once");
        assertTrue(stoodOnCrateCell, "car must pass THROUGH the smashed cell");
    }

    /// The overlay is race-local: the same seed re-run smashes the crate
    /// again (it was intact at race 2 start) and replays byte-identically.
    function test_overlay_resets_between_races() public {
        uint256 id = crateCorridor();
        (bool f1, bytes memory p1) = race(id, 4242);
        (bool f2, bytes memory p2) = race(id, 4242);
        assertTrue(f1 && f2, "both races finish");
        assertEq(keccak256(p1), keccak256(p2), "identical seed => identical replay");
        bool smashed2;
        for (uint256 t = 1; t < p2.length / 3; t++) {
            if (uint8(p2[t * 3 + 2]) & 8 != 0) smashed2 = true;
        }
        assertTrue(smashed2, "race 2 smashes the crate again => it reset to intact");
    }

    /// A speed-2 move whose INTERMEDIATE cell is a crate hops it: the crate
    /// is NOT smashed (no bit3 anywhere) and the car never occupies its cell
    /// (calcNewPos destination-only check, preserved exactly).
    function test_speed2_intermediate_crate_not_smashed() public {
        uint256 id = hopTrack();
        (bool finished, bytes memory pbp) = race(id, 777);
        assertTrue(finished, "car hops the crate onto the finish");
        for (uint256 t = 0; t < pbp.length / 3; t++) {
            assertEq(uint8(pbp[t * 3 + 2]) & 8, 0, "intermediate crate must never smash");
            assertFalse(
                uint8(pbp[t * 3]) == 1 && uint8(pbp[t * 3 + 1]) == 2,
                "car must never stand on the hopped crate cell"
            );
        }
    }

    // ------------------------------------------------------------- training

    /// A training race over a crate track completes and learns (no revert in
    /// applyQUpdates: crate cells carry road progress from the BFS).
    function test_training_race_on_crate_track() public {
        uint256 id = crateCorridor();
        uint256[] memory ids = new uint256[](1);
        ids[0] = uint256(keccak256("crate-trainee"));
        QRaceEngine.RaceCfg memory cfg;
        cfg.training = true;
        cfg.epsPct = 30;
        cfg.seed = 99;
        cfg.raceEps = new uint8[](0);
        (, bool finished,) = engine.runRace(address(this), ids, id, cfg);
        assertTrue(finished, "training race must complete on a crate track");
    }
}
