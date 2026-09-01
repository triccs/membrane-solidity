// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// TERMINAL-CONTENTION A/B — research harness for D14 (merit-priority
// contention) and D15 (finish-zone no-contact) on QUADSTART-M.
//
// Prior finding (research/scuffle-and-state-expansion.md §3c): 194/200
// 4-car QUADSTART-M races end in a finish-adjacent RPS duel (tick >= par-2),
// so the winner is decided by the seeded RPS bandit, not the earned lead.
// weakLast stalled at ~37% (random = 25%).
//
// Design: train ONE 6-brain pool (legacy contention — contention mode only
// affects race time, not the navigation Q-update), gate to a 4-brain field,
// then race the SAME field under three arms with PAIRED seeds:
//   LEGACY  contentionMode=0 noContactTiles=0   (baseline)
//   MERIT   contentionMode=1 noContactTiles=0   (fix A)
//   NOCONT  contentionMode=0 noContactTiles=3   (fix B)
// meritTrace=true in all arms: winner byte |= 0x80 when the duel had a
// progress asymmetry, loser byte |= 0x80 when the higher-progress car won —
// this measures decisiveness IN THE LEGACY ARM too (the ~50% baseline).
//
// Note: rpsDuel learns across races (rpsQ mutates), so arms are sequential,
// not statistically independent; ordering is LEGACY first so its baseline is
// closest to the prior session's. NOCONT can produce same-step co-finishers
// (overlap in the zone) which rankCars breaks by seeded PRNG (D8) — topTies
// counts those races to expose the relocated lottery.
//
// Pre-registered (BEFORE first run):
//  C1 decisiveness: legacy lateMeritWon/lateMeritDuels ~50%; MERIT = 100%
//     by construction (asserted); target >90% for a shippable fix.
//  C2 weakLast: LEGACY ~74/200; a fix should move it materially toward the
//     skill-implied value (weak car eps 12 vs 4). weakWins should DROP.
//  C3 fairness: equal field, each entrant 25±5% (50±10 of 200).
//  C4 NOCONT topTies: if a large share of races end in a D8 rank
//     coin-flip, the lottery merely moved — disqualifying.
//
// Run:  forge test --match-contract ContentionSim -vv

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {ReplayLog} from "./ReplayLog.sol";

contract ContentionSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256 track;
    uint16 par;

    uint16 constant BUDGET = 400;
    uint16 constant NRACES = 200;

    // QUADSTART-M, byte-identical to test/QuadSim.t.sol rowsM()
    function rowsM() internal pure returns (string[13] memory r) {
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
        track = tm.addTrack(13, 13, buildTiles(rowsM()));
        (,, par,,,) = tm.getTrack(track);
    }

    function trainOnB(uint256 id, uint16 budget, uint32 seedBase) external {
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
            engine.runRace(address(this), ids, track, cfg);
        }
    }

    function allStartsFinish(uint256 id, uint32 seed) external returns (bool ok, uint16 maxSteps) {
        uint256[] memory ids = new uint256[](4);
        for (uint256 i; i < 4; i++) ids[i] = id;
        QRaceEngine.RaceCfg memory cfg;
        cfg.raceEps = new uint8[](4);
        cfg.seed = seed;
        engine.runRace(address(this), ids, track, cfg);
        (,,,,,,, uint16[] memory steps, bytes memory fin) = engine.getLastRace(address(this));
        ok = true;
        for (uint256 i; i < 4; i++) {
            if (fin[i] == 0) ok = false;
            if (steps[i] > maxSteps) maxSteps = steps[i];
        }
    }

    struct ArmStats {
        uint16[4] wins;      // equal field: wins per entrant index
        uint16 lateDuelRaces; // races with any duel at tick >= par-2
        uint32 duels;         // all duel events
        uint32 meritDuels;    // duels with a progress asymmetry
        uint32 meritWon;      // ... won by the higher-progress car
        uint32 lateMeritDuels;
        uint32 lateMeritWon;
        uint16 topTies;       // races where rank0/rank1 finished on equal steps
    }

    function raceCfg(uint8 mode, uint8 zone, bool bo3, uint8[] memory eps, uint32 seed)
        internal pure returns (QRaceEngine.RaceCfg memory cfg)
    {
        cfg.raceEps = eps;
        cfg.seed = seed;
        cfg.contentionMode = mode;
        cfg.noContactTiles = zone;
        cfg.bo3Duels = bo3;
        cfg.meritTrace = true;
    }

    function equalArm(uint256[4] memory ids4, uint8 mode, uint8 zone, bool bo3, uint32 seedBase)
        external
        returns (ArmStats memory st)
    {
        uint256[] memory ids = new uint256[](4);
        for (uint256 i; i < 4; i++) ids[i] = ids4[i];
        uint8[] memory eps = new uint8[](4);
        for (uint256 i; i < 4; i++) eps[i] = 4;
        for (uint32 r = 0; r < NRACES; r++) {
            vm.recordLogs();
            engine.runRace(address(this), ids, track, raceCfg(mode, zone, bo3, eps, seedBase + r * 7919));
            (,,,,,, bytes memory rankIdx, uint16[] memory steps, bytes memory fin) =
                engine.getLastRace(address(this));
            (,, , bytes memory rps) = ReplayLog.last(vm.getRecordedLogs());
            st.wins[uint8(rankIdx[0])]++;
            bool late;
            for (uint256 k; k + 2 < rps.length; k += 3) {
                uint8 tick = uint8(rps[k]);
                bool merit = uint8(rps[k + 1]) & 0x80 != 0;
                bool mWon = uint8(rps[k + 2]) & 0x80 != 0;
                st.duels++;
                if (merit) { st.meritDuels++; if (mWon) st.meritWon++; }
                if (tick >= par - 2) {
                    late = true;
                    if (merit) { st.lateMeritDuels++; if (mWon) st.lateMeritWon++; }
                }
            }
            if (late) st.lateDuelRaces++;
            uint8 r0 = uint8(rankIdx[0]); uint8 r1 = uint8(rankIdx[1]);
            if (fin[r0] != 0 && fin[r1] != 0 && steps[r0] == steps[r1]) st.topTies++;
        }
    }

    function weakArm(uint256[4] memory ids4, uint8 mode, uint8 zone, bool bo3, uint32 seedBase)
        external
        returns (uint16 weakLast, uint16 weakWins)
    {
        uint256[] memory ids = new uint256[](4);
        for (uint256 i; i < 4; i++) ids[i] = ids4[i];
        uint8[] memory eps = new uint8[](4);
        eps[0] = 4; eps[1] = 4; eps[2] = 4; eps[3] = 12;
        for (uint32 r = 0; r < NRACES; r++) {
            engine.runRace(address(this), ids, track, raceCfg(mode, zone, bo3, eps, seedBase + r * 7919));
            (,,,,,, bytes memory rankIdx,,) = engine.getLastRace(address(this));
            if (uint8(rankIdx[3]) == 3) weakLast++;
            if (uint8(rankIdx[0]) == 3) weakWins++;
        }
    }

    function logArm(string memory tag, ArmStats memory st) internal view {
        console2.log(string.concat(
            "EQUALFIELD arm=", tag,
            " e0=", vm.toString(st.wins[0]),
            " e1=", vm.toString(st.wins[1]),
            " e2=", vm.toString(st.wins[2]),
            " e3=", vm.toString(st.wins[3]),
            " lateDuelRaces=", vm.toString(st.lateDuelRaces), "/200",
            " topTies=", vm.toString(st.topTies)
        ));
        console2.log(string.concat(
            "DECISIVE arm=", tag,
            " duels=", vm.toString(st.duels),
            " meritDuels=", vm.toString(st.meritDuels),
            " meritWon=", vm.toString(st.meritWon),
            " lateMeritDuels=", vm.toString(st.lateMeritDuels),
            " lateMeritWon=", vm.toString(st.lateMeritWon)
        ));
    }

    function test_contention_ab() public {
        console2.log(string.concat(
            "TRACK QUADSTART-M par=", vm.toString(par),
            " equidistant=", tm.equidistantStarts(track) ? "yes" : "no"
        ));

        uint256[6] memory ids = [uint256(9700), 9701, 9702, 9703, 9704, 9705];
        uint256 converged;
        uint256[4] memory field;
        uint256 fi;
        for (uint256 i; i < 6; i++) {
            this.trainOnB(ids[i], BUDGET, uint32(uint256(keccak256(abi.encode("cont", i)))));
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
        if (fi < 4) return;

        // byte-format pin: default cfg (no meritTrace) leaves rps bytes < 0x80
        {
            uint256[] memory ids4 = new uint256[](4);
            for (uint256 i; i < 4; i++) ids4[i] = field[i];
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](4);
            cfg.seed = 0x1234;
            vm.recordLogs();
            engine.runRace(address(this), ids4, track, cfg);
            (,, , bytes memory rps) = ReplayLog.last(vm.getRecordedLogs());
            for (uint256 k; k < rps.length; k++) {
                assertLt(uint8(rps[k]), 0x80, "legacy rps stream must carry no trace bits");
            }
        }

        string[4] memory tags = ["LEGACY", "MERIT", "NOCONT", "MERITB3"];
        uint8[4] memory modes = [0, 1, 0, 1];
        uint8[4] memory zones = [0, 0, 3, 0];
        bool[4] memory bo3s = [false, false, false, true];
        for (uint256 a; a < 4; a++) {
            ArmStats memory st = this.equalArm(field, modes[a], zones[a], bo3s[a], 0xAAAA);
            logArm(tags[a], st);
            (uint16 weakLast, uint16 weakWins) = this.weakArm(field, modes[a], zones[a], bo3s[a], 0xBBBB);
            console2.log(string.concat(
                "WEAKFIELD arm=", tags[a],
                " weakLast=", vm.toString(weakLast), "/200",
                " weakWins=", vm.toString(weakWins), "/200"
            ));
            if (modes[a] == 1) {
                // D14 property pin: merit-asymmetric contentions ALWAYS go to
                // the higher-progress car.
                assertEq(st.meritWon, st.meritDuels, "D14: merit holder must win every asymmetric duel");
            }
            // D15 note: lateDuelRaces should drop sharply under NOCONT but not
            // to zero — a tick>=par-2 duel between laggards far from the
            // finish is still legal. Reported, not asserted.
        }
    }
}
