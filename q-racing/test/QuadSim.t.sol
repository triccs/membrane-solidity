// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// QUADSTART SIMULATION — research harness for the 4-start tier-race track
// and end-to-end validation of D13 (in-engine training start rotation).
//
// QUADSTART: 4 corner starts, rotationally symmetric arms, par 10, corridors
// disjoint until the center finish. Symmetric geometry is normally
// unlearnable (mirrored segments alias into one state wanting opposite
// actions); the paint DIRECTION-PARITY rule fixes it: every leftward/upward
// segment is paint (0x00), every rightward/downward segment plain road, so
// each direction-class owns its observation states.
//
// Pre-registered (BEFORE first run):
//  Q1 learnability: >=5/6 brains converge (finish greedy from ALL 4 starts);
//     dud rate not worse than LEGEND baseline (2/6).
//  Q2 D13 end-to-end: plain trainBrain on the 4-start track (no harness
//     rotation trick) suffices — brains finish from every start.
//  Q3 start fairness: in 4-car equal-brain races, each start slot wins
//     20-30% (D10 shuffle + equidistance; the old fixed-slot measurement
//     saw one slot take 90-100%).
//  Q4 skill: a 3-good-1-weak field (weak = eps 12) → the weak car finishes
//     last >=60% of races.
//  Q5 merge contention: fraction of races decided by a finish-adjacent RPS
//     duel (tick >= par-2) — reported, no pass bar (design tension to size).
//
// Run:  forge test --match-contract QuadSim -vv

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {TrackData} from "../script/TrackData.sol";
import {ReplayLog} from "./ReplayLog.sol";

contract QuadSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256 track;

    uint16 constant BUDGET = 400; // 4 corridors x ~100 episodes each under D13

    function rows() internal pure returns (string[13] memory r) {
        // arms: NW down x=1 then right y=6 (plain); NE left y=1 (paint) then
        // down x=6 (plain); SE up x=11 (paint) then left y=6 (paint);
        // SW right y=11 (plain) then up x=6 (paint).
        r[0]  = "#############";
        r[1]  = "#S####pppppS#";
        r[2]  = "#.####.####.#";
        r[3]  = "#.####.####.#";
        r[4]  = "#.####.####.#";
        r[5]  = "#.####.####.#";
        r[6]  = "#.....F pppp#";
        r[7]  = "#.####p####p#";
        r[8]  = "#.####p####p#";
        r[9]  = "#.####p####p#";
        r[10] = "#.####p####p#";
        r[11] = "#S....p####S#";
        r[12] = "#############";
    }

    function buildTiles(string[13] memory r) internal pure returns (bytes memory tiles) {
        tiles = new bytes(13 * 13);
        for (uint256 y; y < 13; y++) {
            bytes memory b = bytes(r[y]);
            require(b.length == 13, "row len");
            for (uint256 x; x < 13; x++) {
                bytes1 c = b[x];
                uint8 v;
                if (c == "#") v = 0x11;
                else if (c == ".") v = 0x10;
                else if (c == "S") v = 0x18;
                else if (c == "F") v = 0x14;
                else if (c == "p") v = 0x00;
                else if (c == " ") v = 0x00;
                else revert("bad char");
                tiles[y * 13 + x] = bytes1(v);
            }
        }
    }

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
        track = tm.addTrack(13, 13, buildTiles(rows()));
    }

    function trainBrain(uint256 id, uint32 seedBase) external {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 s = 0; s < BUDGET; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            uint256 drop = uint256(s) * 8 / 10;
            cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.seed = seedBase + s * 137;
            cfg.alphaPpm = 100_000;
            engine.runRace(address(this), ids, track, cfg);
        }
    }

    /// Greedy solo check from each start: needs single-start variants? No —
    /// solo non-training races always use starts[0], so per-start checks use
    /// 4-car races with clones. Instead: greedy solo = start[0] only; the
    /// all-start check runs a 4-car race of 4 copies of the same brain and
    /// requires ALL to finish (each copy runs one corridor).
    function allStartsFinish(uint256 id, uint32 seed) external returns (bool ok, uint16 maxSteps) {
        uint256[] memory ids = new uint256[](4);
        for (uint256 i; i < 4; i++) ids[i] = id;
        QRaceEngine.RaceCfg memory cfg;
        cfg.raceEps = new uint8[](4); // all greedy
        cfg.seed = seed;
        engine.runRace(address(this), ids, track, cfg);
        (,,,,,,, uint16[] memory steps, bytes memory fin) = engine.getLastRace(address(this));
        ok = true;
        for (uint256 i; i < 4; i++) {
            if (fin[i] == 0) ok = false;
            if (steps[i] > maxSteps) maxSteps = steps[i];
        }
    }

    /// n races of 4 distinct converged brains at eps 4; tallies wins per
    /// ENTRANT INDEX (start slots are shuffled by D10 per seed, so entrant
    /// index is the fairness unit players experience).
    function equalField(uint256[4] memory ids4, uint16 n, uint32 seedBase)
        external
        returns (uint16[4] memory wins, uint16 lateDuels)
    {
        uint256[] memory ids = new uint256[](4);
        for (uint256 i; i < 4; i++) ids[i] = ids4[i];
        uint8[] memory eps = new uint8[](4);
        for (uint256 i; i < 4; i++) eps[i] = 4;
        for (uint32 r = 0; r < n; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = eps;
            cfg.seed = seedBase + r * 7919;
            vm.recordLogs();
            engine.runRace(address(this), ids, track, cfg);
            (,,,,,, bytes memory rankIdx,,) = engine.getLastRace(address(this));
            (,, , bytes memory rps) = ReplayLog.last(vm.getRecordedLogs());
            wins[uint8(rankIdx[0])]++;
            for (uint256 k; k + 2 < rps.length; k += 3) {
                if (uint8(rps[k]) >= 8) { lateDuels++; break; } // any duel at tick >= par-2
            }
        }
    }

    /// 3 good brains at eps 4, one weak entrant (eps 12). Returns how often
    /// the weak entrant (always entrant index 3) finishes LAST.
    function weakField(uint256[4] memory ids4, uint16 n, uint32 seedBase)
        external
        returns (uint16 weakLast)
    {
        uint256[] memory ids = new uint256[](4);
        for (uint256 i; i < 4; i++) ids[i] = ids4[i];
        uint8[] memory eps = new uint8[](4);
        eps[0] = 4; eps[1] = 4; eps[2] = 4; eps[3] = 12;
        for (uint32 r = 0; r < n; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = eps;
            cfg.seed = seedBase + r * 7919;
            engine.runRace(address(this), ids, track, cfg);
            (,,,,,, bytes memory rankIdx,,) = getLR();
            if (uint8(rankIdx[3]) == 3) weakLast++;
        }
    }

    function getLR() internal view returns (
        uint8, bool, uint16, uint8, uint8, bytes32, bytes memory, uint16[] memory, bytes memory
    ) {
        return engine.getLastRace(address(this));
    }

    // ---- QUADSTART-M: arms pair-merge mid-race (north pair at (6,1),
    // south pair at (6,11)) so contention happens at tick ~5 with recovery
    // room, instead of a 4-way duel at the line (v1: 195/200 races ended in
    // a finish-adjacent duel and weakLast was only 38.5%).
    function rowsM() internal pure returns (string[13] memory r) {
        // y1/y11: west half plain (rightward), merge cell (6,y) plain, east
        // half paint (leftward); shared columns x=6 down (plain) / up (paint)
        r[0]  = "#############";
        r[1]  = "#S.....ppppS#";
        r[2]  = "######.######";
        r[3]  = "######.######";
        r[4]  = "######.######";
        r[5]  = "######.######";
        r[6]  = "######F######";
        r[7]  = "######p######";
        r[8]  = "######p######";
        r[9]  = "######p######";
        r[10] = "######p######";
        r[11] = "#S.....ppppS#";
        r[12] = "#############";
    }

    function test_quadstartM() public {
        uint256 trk = tm.addTrack(13, 13, buildTiles(rowsM()));
        (,, uint16 fastest,,, bytes memory starts) = tm.getTrack(trk);
        console2.log(string.concat(
            "TRACK QUADSTART-M par=", vm.toString(fastest),
            " starts=", vm.toString(starts.length / 2),
            " equidistant=", tm.equidistantStarts(trk) ? "yes" : "no"
        ));
        runQuadArm("QSM", trk);
    }

    function runQuadArm(string memory tag, uint256 trk) internal {
        uint256[6] memory ids = [uint256(9600), 9601, 9602, 9603, 9604, 9605];
        uint256 converged;
        uint256[4] memory field;
        uint256 fi;
        for (uint256 i; i < 6; i++) {
            this.trainOn(ids[i], trk, uint32(uint256(keccak256(abi.encode(tag, i)))));
            (bool ok, uint16 maxSteps) = this.allStartsFinishOn(ids[i], trk, 4242);
            console2.log(string.concat(
                "BRAIN arm=", tag,
                " id=", vm.toString(ids[i]),
                " allStartsFinish=", ok ? "yes" : "no",
                " maxSteps=", vm.toString(maxSteps)
            ));
            if (ok) {
                converged++;
                if (fi < 4) field[fi++] = ids[i];
            }
        }
        console2.log(string.concat("CONVERGED arm=", tag, " n=", vm.toString(converged), "/6"));
        if (fi < 4) return;
        (uint16[4] memory wins, uint16 lateDuels) = this.equalFieldOn(field, trk, 200, 0xAAAA);
        console2.log(string.concat(
            "EQUALFIELD arm=", tag,
            " e0=", vm.toString(wins[0]),
            " e1=", vm.toString(wins[1]),
            " e2=", vm.toString(wins[2]),
            " e3=", vm.toString(wins[3]),
            " lateDuelRaces=", vm.toString(lateDuels), "/200"
        ));
        uint16 weakLast = this.weakFieldOn(field, trk, 200, 0xBBBB);
        console2.log(string.concat("WEAKFIELD arm=", tag, " weakLast=", vm.toString(weakLast), "/200"));
    }

    /// LEGEND 4-car baseline: how discriminative is an EXISTING single-start
    /// track in the same weak-field setup? Gives weakLast a comparison point.
    function test_legendWeakBaseline() public {
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.LEGEND();
        uint256 trk = tm.addTrack(w, h, tiles);
        uint256[4] memory field = [uint256(9650), 9651, 9652, 9653];
        for (uint256 i; i < 4; i++) {
            this.trainOnB(field[i], trk, 560, uint32(uint256(keccak256(abi.encode("lgb", i)))));
        }
        uint16 weakLast = this.weakFieldOn(field, trk, 200, 0xCCCC);
        console2.log(string.concat("WEAKFIELD arm=LEGEND weakLast=", vm.toString(weakLast), "/200"));
    }

    // generic-track variants of the phase helpers
    function trainOn(uint256 id, uint256 trk, uint32 seedBase) external {
        this.trainOnB(id, trk, BUDGET, seedBase);
    }

    function trainOnB(uint256 id, uint256 trk, uint16 budget, uint32 seedBase) external {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 s = 0; s < budget; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            uint256 drop = uint256(s) * 8 / 10;
            cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.seed = seedBase + s * 137;
            cfg.alphaPpm = 100_000;
            engine.runRace(address(this), ids, trk, cfg);
        }
    }

    function allStartsFinishOn(uint256 id, uint256 trk, uint32 seed) external returns (bool ok, uint16 maxSteps) {
        uint256[] memory ids = new uint256[](4);
        for (uint256 i; i < 4; i++) ids[i] = id;
        QRaceEngine.RaceCfg memory cfg;
        cfg.raceEps = new uint8[](4);
        cfg.seed = seed;
        engine.runRace(address(this), ids, trk, cfg);
        (,,,,,,, uint16[] memory steps, bytes memory fin) = engine.getLastRace(address(this));
        ok = true;
        for (uint256 i; i < 4; i++) {
            if (fin[i] == 0) ok = false;
            if (steps[i] > maxSteps) maxSteps = steps[i];
        }
    }

    function equalFieldOn(uint256[4] memory ids4, uint256 trk, uint16 n, uint32 seedBase)
        external
        returns (uint16[4] memory wins, uint16 lateDuels)
    {
        uint256[] memory ids = new uint256[](4);
        for (uint256 i; i < 4; i++) ids[i] = ids4[i];
        uint8[] memory eps = new uint8[](4);
        for (uint256 i; i < 4; i++) eps[i] = 4;
        for (uint32 r = 0; r < n; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = eps;
            cfg.seed = seedBase + r * 7919;
            vm.recordLogs();
            engine.runRace(address(this), ids, trk, cfg);
            (,,,,,, bytes memory rankIdx,,) = engine.getLastRace(address(this));
            (,, , bytes memory rps) = ReplayLog.last(vm.getRecordedLogs());
            wins[uint8(rankIdx[0])]++;
            for (uint256 k; k + 2 < rps.length; k += 3) {
                if (uint8(rps[k]) >= 8) { lateDuels++; break; }
            }
        }
    }

    function weakFieldOn(uint256[4] memory ids4, uint256 trk, uint16 n, uint32 seedBase)
        external
        returns (uint16 weakLast)
    {
        uint256[] memory ids = new uint256[](4);
        for (uint256 i; i < 4; i++) ids[i] = ids4[i];
        uint8[] memory eps = new uint8[](4);
        eps[0] = 4; eps[1] = 4; eps[2] = 4; eps[3] = 12;
        for (uint32 r = 0; r < n; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = eps;
            cfg.seed = seedBase + r * 7919;
            engine.runRace(address(this), ids, trk, cfg);
            (,,,,,, bytes memory rankIdx,,) = getLR();
            if (uint8(rankIdx[3]) == 3) weakLast++;
        }
    }

    function test_quadstart() public {
        (,, uint16 fastest,,, bytes memory starts) = tm.getTrack(track);
        console2.log(string.concat(
            "TRACK QUADSTART par=", vm.toString(fastest),
            " starts=", vm.toString(starts.length / 2)
        ));

        uint256[6] memory ids = [uint256(9500), 9501, 9502, 9503, 9504, 9505];
        uint256 converged;
        uint256[4] memory field;
        uint256 fi;
        for (uint256 i; i < 6; i++) {
            this.trainBrain(ids[i], uint32(uint256(keccak256(abi.encode("quad", i)))));
            (bool ok, uint16 maxSteps) = this.allStartsFinish(ids[i], 4242);
            console2.log(string.concat(
                "BRAIN id=", vm.toString(ids[i]),
                " allStartsFinish=", ok ? "yes" : "no",
                " maxSteps=", vm.toString(maxSteps)
            ));
            if (ok) {
                converged++;
                if (fi < 4) field[fi++] = ids[i];
            }
        }
        console2.log(string.concat("CONVERGED n=", vm.toString(converged), "/6"));
        if (fi < 4) return; // not enough for field tests; logs tell the story

        (uint16[4] memory wins, uint16 lateDuels) = this.equalField(field, 200, 0xAAAA);
        console2.log(string.concat(
            "EQUALFIELD wins entrant0=", vm.toString(wins[0]),
            " e1=", vm.toString(wins[1]),
            " e2=", vm.toString(wins[2]),
            " e3=", vm.toString(wins[3]),
            " lateDuelRaces=", vm.toString(lateDuels), "/200"
        ));

        uint16 weakLast = this.weakField(field, 200, 0xBBBB);
        console2.log(string.concat("WEAKFIELD weakLast=", vm.toString(weakLast), "/200"));
    }
}
