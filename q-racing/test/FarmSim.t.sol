// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// COOPERATIVE-CREDIT experiment (research/coop-farming.md — the gating
// research question): does team-reward TD learn DIVISION OF LABOR?
//
// Substrate: the RACE-SCOPED EVENT-REWARD hook (RaceCfg.crateReward /
// crateRewardTeam) with crates standing in for farm plots. Field track:
// 11-wide, two parallel crate-strewn lanes (5 crates each) with a natural
// left/right split — two tabular pets start adjacent at the top, finish row
// at the bottom.
//
// Arms (SAME seeds across arms; 2 co-trained tabular pets per arm):
//   ARM A — INDIVIDUAL credit: crateReward=+8, crateRewardTeam=false
//           (the smashing car alone is paid per smash)
//   ARM B — TEAM credit:       crateReward=+8, crateRewardTeam=true
//           (EVERY car is paid +8 per smash by ANY car that tick)
//
// Readout (4 eval races, frozen policies, small nerve): per-car smash count
// and lane attribution decoded from the pbp replay bytes — 3 bytes per car
// per tick (x, y, flags), flags bit3 = crateSmash, x < 5 = LEFT lane,
// x > 5 = RIGHT lane (the center column x==5 carries no crates).
//
// Verdict axes: division of labor (each car owns one lane), pile-up (both
// cars smash in the same lane), free-riding (team credit -> one car stops
// smashing).
//
// Run:  FOUNDRY_PROFILE=sims forge test --match-contract FarmSim -vv

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {ReplayLog} from "./ReplayLog.sol";

contract FarmSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256 track;
    uint16 par;

    uint16 constant BUDGET = 800; // training races per arm
    uint16 constant EVALS = 4;    // eval races per arm
    uint16 constant TICKS = 60;   // cfg.maxTicks

    // FIELD track, 11 wide x 10 tall. Two start cells adjacent at top
    // center; the ONLY routes to the finish descend through one of two
    // 1-wide crate lanes (columns 2 and 8, 5 crates each) — v1 of this field
    // had an open center and both arms learned to race straight through and
    // smash NOTHING (racing reward dominates optional side-work; measured
    // 0/40). Forcing the lanes makes crate work the ROUTE, so the division-
    // of-labor signal is the LANE CHOICE: split (one car per lane, parallel
    // smashing) vs pile-up/free-ride (follow the leader through the lane it
    // already cleared). Crates are BFS-passable so the track validates; an
    // intact crate observes as a wall until smashed.
    // v2 lesson (lanes at x=2/x=8): the lane ENTRANCE was state-aliased —
    // every top-row cell reads "wall below" (an intact crate observes as a
    // wall), so the 625-state tabular brain could not see where the lanes
    // were (the line-spread finding: symmetric untextured alternates are
    // unlearnable under aliasing) and mostly failed to finish. v3 puts the
    // lanes in the EDGE columns: the entrance corners carry a unique 4-dir
    // signature (left=wall+right=road vs left=road+right=wall) and in-lane
    // cells self-identify (walls BOTH sides), so "down" generalizes down the
    // lane.
    //   x: 0123456789A
    function rows() internal pure returns (string[10] memory r) {
        r[0] = "###########";
        r[1] = "#....SS...#";
        r[2] = "#C#######C#";
        r[3] = "#C#######C#";
        r[4] = "#C#######C#";
        r[5] = "#C#######C#";
        r[6] = "#C#######C#";
        r[7] = "#.........#";
        r[8] = "#....F....#";
        r[9] = "###########";
    }

    function buildTiles(string[10] memory r) internal pure returns (bytes memory tiles) {
        tiles = new bytes(11 * 10);
        for (uint256 y; y < 10; y++) {
            bytes memory b = bytes(r[y]);
            require(b.length == 11, "row len");
            for (uint256 x; x < 11; x++) {
                bytes1 c = b[x];
                uint8 v;
                if (c == "#") v = 0x11;
                else if (c == ".") v = 0x10;
                else if (c == "S") v = 0x18;
                else if (c == "F") v = 0x14;
                else if (c == "C") v = 0xF0; // crate
                else revert("bad char");
                tiles[y * 11 + x] = bytes1(v);
            }
        }
    }

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
        track = tm.addTrack(11, 10, buildTiles(rows()));
        (,, par,,,) = tm.getTrack(track);
    }

    function trainCfg(uint32 s, uint32 seedBase, bool team) internal pure returns (QRaceEngine.RaceCfg memory cfg) {
        cfg.training = true;
        uint256 drop = uint256(s) * 8 / 10;
        cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
        cfg.decay = true;
        cfg.raceEps = new uint8[](0);
        cfg.seed = seedBase + s * 137;
        cfg.alphaPpm = 100_000;
        cfg.maxTicks = TICKS;
        cfg.crateReward = 8;
        cfg.crateRewardTeam = team;
    }

    /// Co-train the PAIR: both pets in every training race (they learn with
    /// and around each other — the whole point of the experiment).
    function trainPair(uint256 idA, uint256 idB, bool team, uint32 seedBase) external {
        uint256[] memory ids = new uint256[](2);
        ids[0] = idA;
        ids[1] = idB;
        for (uint32 s = 0; s < BUDGET; s++) {
            engine.runRace(address(this), ids, track, trainCfg(s, seedBase, team));
        }
    }

    struct EvalStats {
        uint32[2] smashes;   // per car
        uint32[2] left;      // per car, smashes in LEFT lane (x < 5)
        uint32[2] right;     // per car, smashes in RIGHT lane (x > 5)
        uint32 total;        // team total over all eval races
        uint32[2] finishes;  // races finished per car
    }

    /// Frozen-policy eval (training=false, tiny nerve so a cached bad argmax
    /// can't deadlock) — smashes decoded from the replay bytes.
    function evalPair(uint256 idA, uint256 idB, uint32 seedBase) external returns (EvalStats memory st) {
        uint256[] memory ids = new uint256[](2);
        ids[0] = idA;
        ids[1] = idB;
        for (uint32 e = 0; e < EVALS; e++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](2);
            cfg.raceEps[0] = 10;
            cfg.raceEps[1] = 10;
            cfg.seed = seedBase + e * 7919;
            cfg.maxTicks = TICKS;
            vm.recordLogs();
            engine.runRace(address(this), ids, track, cfg);
            (,, bytes memory pbp,) = ReplayLog.last(vm.getRecordedLogs());
            (,,,,,,,, bytes memory fin) = engine.getLastRace(address(this));
            for (uint256 c; c < 2; c++) if (fin[c] != 0) st.finishes[c]++;
            // pbp: snapshots of 2 cars x 3 bytes; snapshot t, car c at
            // offset (t*2 + c)*3. bit3 of the flags byte = crateSmash.
            uint256 snaps = pbp.length / 6;
            for (uint256 t = 1; t < snaps; t++) {
                for (uint256 c; c < 2; c++) {
                    uint256 o = (t * 2 + c) * 3;
                    if (uint8(pbp[o + 2]) & 8 != 0) {
                        st.smashes[c]++;
                        st.total++;
                        uint8 x = uint8(pbp[o]);
                        if (x < 5) st.left[c]++;
                        else if (x > 5) st.right[c]++;
                    }
                }
            }
        }
    }

    function logArm(string memory tag, EvalStats memory st) internal pure {
        console2.log(string.concat(
            "ARM=", tag,
            " totalSmashes=", vm.toString(st.total), "/", vm.toString(uint256(EVALS) * 10),
            " (", vm.toString(EVALS), " races x 10 crates)"
        ));
        for (uint256 c; c < 2; c++) {
            console2.log(string.concat(
                "ARM=", tag,
                " car=", vm.toString(c),
                " smashes=", vm.toString(st.smashes[c]),
                " left=", vm.toString(st.left[c]),
                " right=", vm.toString(st.right[c]),
                " finishes=", vm.toString(st.finishes[c]), "/", vm.toString(EVALS)
            ));
        }
    }

    function test_coop_credit() public {
        console2.log(string.concat(
            "FIELD 11x10 par=", vm.toString(par),
            " crates=10 (5/lane) budget=", vm.toString(BUDGET),
            " ticks=", vm.toString(TICKS)
        ));

        // Two independent seed pairings (replication guard); each arm pair
        // trains fresh pet ids with the SAME seedBase across arms.
        uint32[2] memory seedBases = [uint32(0xFA11), 0xBEE5];
        for (uint256 rep; rep < 2; rep++) {
            uint256 base = 8801 + rep * 100;
            this.trainPair(base, base + 1, false, seedBases[rep]);
            EvalStats memory a = this.evalPair(base, base + 1, 0xE0E0 + uint32(rep));
            logArm(string.concat("A-INDIV rep=", vm.toString(rep)), a);

            this.trainPair(base + 10, base + 11, true, seedBases[rep]);
            EvalStats memory b = this.evalPair(base + 10, base + 11, 0xE0E0 + uint32(rep));
            logArm(string.concat("B-TEAM rep=", vm.toString(rep)), b);
        }
    }
}
