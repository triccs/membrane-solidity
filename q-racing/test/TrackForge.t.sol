// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// TRACKFORGE — track-authoring corpus + validation sims for the
// research/track-authoring-rules.md ruleset.
//
// Clones the QuadSim / ContentionSim harness patterns (trainOnB /
// allStartsFinishOn; 400-560-race training budgets, 200-race measurement
// cells, PAIRED seeds derived from keccak), refined into clone-isolated
// metrics: slotFairnessOn (4 clones — pure D10 slot draw), weakClonesOn
// (4 clones, entrant 3 at eps 12 — pure noise handicap), equalFieldOn
// (4 distinct brains — brain-quality spread). TIER candidates race with
// cfg.contentionMode = 1 (D14 merit-priority) + cfg.bo3Duels (D16),
// matching production tier races (script/Deploy.s.sol). 2-car venue
// candidates race legacy contention + bo3, the money-venue physics.
//
// Goal (from research/terminal-contention.md open item): on the shipped
// QUADSTART-M every arm is exactly par, so clean runs tie EXACTLY and
// weakLast caps ~41% under merit-priority (random = 25%). The lever is track
// GEOMETRY: texture-distinct NEAR-EQUAL alternate lines (line-spread recipe,
// 76% skill-tracking on 2-car) so a weaker brain's noisier policy reliably
// costs finishing TIME. This file authors and measures such tracks.
//
// Run structure only (cheap):  forge test --match-test test_structures -vv
// Run a candidate (heavy):      forge test --match-test test_forge_QMFORK -vv
// Run everything:               forge test --match-contract TrackForge -vv

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {TrackData} from "../script/TrackData.sol";
import {Learnability} from "../src/MazeGen.sol";
import {ReplayLog} from "./ReplayLog.sol";

contract TrackForge is Test {
    TrackManager tm;
    QRaceEngine engine;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
    }

    // ------------------------------------------------------------ ascii build
    // '#'=wall 0x11  '.'=road 0x10  'S'=start 0x18  'F'=finish 0x14
    // 'g'=goo 0x12   'B'=boost 0x30  'p'/' '=paint 0x00 (road physics, D12 flag6)
    function ch(bytes1 c) internal pure returns (uint8 v) {
        if (c == "#") v = 0x11;
        else if (c == ".") v = 0x10;
        else if (c == "S") v = 0x18;
        else if (c == "F") v = 0x14;
        else if (c == "g") v = 0x12;
        else if (c == "B") v = 0x30;
        else if (c == "p") v = 0x00;
        else if (c == " ") v = 0x00;
        else revert("bad char");
    }

    function build(string[13] memory r) internal pure returns (uint8 w, uint8 h, bytes memory tiles) {
        w = 13; h = 13;
        tiles = new bytes(169);
        for (uint256 y; y < 13; y++) {
            bytes memory b = bytes(r[y]);
            require(b.length == 13, "row13");
            for (uint256 x; x < 13; x++) tiles[y * 13 + x] = bytes1(ch(b[x]));
        }
    }

    function build15(string[15] memory r) internal pure returns (uint8 w, uint8 h, bytes memory tiles) {
        w = 15; h = 15;
        tiles = new bytes(225);
        for (uint256 y; y < 15; y++) {
            bytes memory b = bytes(r[y]);
            require(b.length == 15, "row15");
            for (uint256 x; x < 15; x++) tiles[y * 15 + x] = bytes1(ch(b[x]));
        }
    }

    // =====================================================================
    //  FOUR-START TIER CANDIDATES
    // =====================================================================

    // QMFORK — QUADSTART-M skeleton (4 corner starts, N/S pairs merge, par 10,
    // direction-parity paint) with a +2 PAINT detour carved into each shared
    // descent. The detour is an isolated pocket that rejoins the fast lane:
    // fast=5, slow=7 from the merge. Converged brains prefer fast; an eps-noisy
    // brain diverts onto the +2 pocket more often -> reliably slower.
    function rowsQMFORK() internal pure returns (string[13] memory r) {
        r[0]  = "#############";
        r[1]  = "#S.....ppppS#"; // N: west (1,1) right, east (11,1) left(paint), merge (6,1)
        r[2]  = "######.######"; // fast x=6; (5,2) wall isolates detour top
        r[3]  = "#####p.######"; // detour x=5 (paint), enters via (6,3)
        r[4]  = "#####p.######";
        r[5]  = "#####p.######"; // detour rejoins fast at (6,5) via (5,5)
        r[6]  = "######F######"; // finish (6,6)
        r[7]  = "#####.p######"; // S descent fast x=6 (paint, upward); detour x=5 (plain)
        r[8]  = "#####.p######";
        r[9]  = "#####.p######";
        r[10] = "######p######"; // (5,10) wall isolates S detour bottom
        r[11] = "#S.....ppppS#"; // S starts, merge (6,11)
        r[12] = "#############";
    }

    // QMGOO — identical skeleton, detour pockets are GOO (skip-turn) not paint.
    // A diversion onto the pocket costs a skip AND the +2 distance, the
    // strongest per-deviation penalty. Tests goo as the weakLast lever.
    function rowsQMGOO() internal pure returns (string[13] memory r) {
        r[0]  = "#############";
        r[1]  = "#S.....ppppS#";
        r[2]  = "######.######";
        r[3]  = "#####g.######";
        r[4]  = "#####g.######";
        r[5]  = "#####g.######";
        r[6]  = "######F######";
        r[7]  = "#####gp######";
        r[8]  = "#####gp######";
        r[9]  = "#####gp######";
        r[10] = "######p######";
        r[11] = "#S.....ppppS#";
        r[12] = "#############";
    }

    // QMFORK15 — 15x15 version, par 12 (longer arms) with the same +2 paint
    // detour. Tests whether LENGTH (more ticks -> lower eps-12 clean-run prob)
    // compounds with the detour to lift weakLast further.
    function rowsQMFORK15() internal pure returns (string[15] memory r) {
        r[0]  = "###############";
        r[1]  = "#S......pppppS#"; // west (1,1) right to merge (7,1); east (13,1) left(paint)
        r[2]  = "#######.#######"; // fast x=7; (6,2) wall isolates detour top
        r[3]  = "######p.#######"; // detour x=6 (paint)
        r[4]  = "######p.#######";
        r[5]  = "######p.#######";
        r[6]  = "######p.#######"; // detour rejoins at (7,6) via (6,6)
        r[7]  = "#######F#######"; // finish (7,7)
        r[8]  = "######.p#######"; // S fast x=7 (paint), detour x=6 (plain)
        r[9]  = "######.p#######";
        r[10] = "######.p#######";
        r[11] = "######.p#######";
        r[12] = "#######p#######"; // (6,12) wall isolates S detour bottom
        r[13] = "#S......pppppS#";
        r[14] = "###############";
    }

    // QMGAUNT — QUADSTART-M skeleton with GOO GAUNTLET flanks: the vertical
    // racing lines are flanked by passable goo columns instead of walls, so a
    // noise deviation costs ~3 steps (step onto goo + skip + step back)
    // instead of the ~1 of a wall bounce. Amplifies the eps-12 handicap into
    // finishing time without touching par (goo columns are BFS-equal but
    // skip-taxed). Direction parity kept (N descent plain, S ascent paint).
    function rowsQMGAUNT() internal pure returns (string[13] memory r) {
        r[0]  = "#############";
        r[1]  = "#S.....ppppS#";
        r[2]  = "#####g.g#####";
        r[3]  = "#####g.g#####";
        r[4]  = "#####g.g#####";
        r[5]  = "#####g.g#####";
        r[6]  = "######F######";
        r[7]  = "#####gpg#####";
        r[8]  = "#####gpg#####";
        r[9]  = "#####gpg#####";
        r[10] = "#####gpg#####";
        r[11] = "#S.....ppppS#";
        r[12] = "#############";
    }

    // =====================================================================
    //  TWO-START VENUE CANDIDATES (wager / daily / workshop; 2-car legacy)
    // =====================================================================

    // TWINFORK — TWINSTART skeleton (2 equidistant starts rows 3/9, disjoint
    // corridors, par 13, goo-textured descent/ascent) plus a +2 paint detour
    // pocket on each horizontal run. 2-car venue: faster brain should win by
    // steps (line-spread target 60-76%), equal pair ~50%.
    function rowsTWINFORK() internal pure returns (string[13] memory r) {
        r[0]  = "#############";
        r[1]  = "#############";
        r[2]  = "####pp#######"; // A detour pocket above (4,3)/(5,3)
        r[3]  = "#S..........#"; // start A (1,3) -> right -> down x=11
        r[4]  = "##########g.#";
        r[5]  = "##########g.#";
        r[6]  = "###########F#"; // finish (11,6)
        r[7]  = "###########.#";
        r[8]  = "###########.#";
        r[9]  = "#S..........#"; // start B (1,9) -> right -> up x=11
        r[10] = "####pp#######"; // B detour pocket below (4,9)/(5,9)
        r[11] = "#############";
        r[12] = "#############";
    }

    // =====================================================================
    //  NEGATIVE CONTROLS (the ruleset must predict these FAIL)
    // =====================================================================

    // SYMBARE — QUADSTART pinwheel with every paint (0x00) replaced by plain
    // road (0x10). Rule 1 violation: rotationally-symmetric arms with identical
    // texture alias into shared states demanding opposite actions -> unlearnable
    // -> dud explosion. Also expected aliasPct >> Workshop MAX_ALIAS_PCT (25).
    function rowsSYMBARE() internal pure returns (string[13] memory r) {
        r[0]  = "#############";
        r[1]  = "#S#####....S#"; // placeholder, replaced below
        r[2]  = "#.####.####.#";
        r[3]  = "#.####.####.#";
        r[4]  = "#.####.####.#";
        r[5]  = "#.####.####.#";
        r[6]  = "#.....F.....#";
        r[7]  = "#.####.####.#";
        r[8]  = "#.####.####.#";
        r[9]  = "#.####.####.#";
        r[10] = "#.####.####.#";
        r[11] = "#S....#....S#"; // placeholder, replaced below
        r[12] = "#############";
    }

    // ------------------------------------------------------------ train helpers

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

    /// 4-car race of 4 clones: each copy runs one of the shuffled starts, all
    /// must finish greedily (this is the convergence bar for multi-start).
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

    struct FieldStats {
        uint16[4] wins;
        uint16 lateDuels; // races with any duel at tick >= par-2
        uint16 topTies;   // races where rank0/rank1 tied on steps (D8 coin flip)
    }

    /// 4 equal converged brains (eps 4), n races, contentionMode=mode. Tallies
    /// wins per ENTRANT index (D10 shuffles start slots per seed).
    function equalFieldOn(uint256[4] memory ids4, uint256 trk, uint16 par, uint8 mode, uint16 n, uint32 seedBase)
        external
        returns (FieldStats memory st)
    {
        uint256[] memory ids = new uint256[](4);
        for (uint256 i; i < 4; i++) ids[i] = ids4[i];
        uint8[] memory eps = new uint8[](4);
        for (uint256 i; i < 4; i++) eps[i] = 4;
        for (uint32 r = 0; r < n; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = eps;
            cfg.seed = seedBase + r * 7919;
            cfg.contentionMode = mode;
            cfg.bo3Duels = true; // D16: production venue duel physics
            vm.recordLogs();
            engine.runRace(address(this), ids, trk, cfg);
            (,,,,,, bytes memory rankIdx, uint16[] memory steps, bytes memory fin) =
                engine.getLastRace(address(this));
            (,, , bytes memory rps) = ReplayLog.last(vm.getRecordedLogs());
            st.wins[uint8(rankIdx[0])]++;
            for (uint256 k; k + 2 < rps.length; k += 3) {
                if (uint8(rps[k]) + 2 >= par) { st.lateDuels++; break; }
            }
            uint8 r0 = uint8(rankIdx[0]); uint8 r1 = uint8(rankIdx[1]);
            if (fin[r0] != 0 && fin[r1] != 0 && steps[r0] == steps[r1]) st.topTies++;
        }
    }

    /// SLOT FAIRNESS: 4 CLONES of one converged brain, all eps 4. Isolates the
    /// D10 start-slot draw from brain-skill differences (distinct brains would
    /// conflate the two). Wins by entrant index should be ~25% each on an
    /// equidistant track — this is the true "fairness 25±5%/slot" test.
    function slotFairnessOn(uint256 id, uint256 trk, uint16 par, uint8 mode, uint16 n, uint32 seedBase)
        external
        returns (FieldStats memory st)
    {
        uint256[] memory ids = new uint256[](4);
        for (uint256 i; i < 4; i++) ids[i] = id;
        uint8[] memory eps = new uint8[](4);
        for (uint256 i; i < 4; i++) eps[i] = 4;
        for (uint32 r = 0; r < n; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = eps;
            cfg.seed = seedBase + r * 7919;
            cfg.contentionMode = mode;
            cfg.bo3Duels = true; // D16: production venue duel physics
            vm.recordLogs();
            engine.runRace(address(this), ids, trk, cfg);
            (,,,,,, bytes memory rankIdx, uint16[] memory steps, bytes memory fin) =
                engine.getLastRace(address(this));
            (,, , bytes memory rps) = ReplayLog.last(vm.getRecordedLogs());
            st.wins[uint8(rankIdx[0])]++;
            for (uint256 k; k + 2 < rps.length; k += 3) {
                if (uint8(rps[k]) + 2 >= par) { st.lateDuels++; break; }
            }
            uint8 r0 = uint8(rankIdx[0]); uint8 r1 = uint8(rankIdx[1]);
            if (fin[r0] != 0 && fin[r1] != 0 && steps[r0] == steps[r1]) st.topTies++;
        }
    }

    /// WEAKLAST (clone-isolated): 4 clones of one brain, entrant 3 at eps 12,
    /// the rest eps 4. Same policy, only the exploration-noise handicap differs,
    /// so this measures purely whether the track converts extra noise into lost
    /// finishing time. weak = eps 12 per the mission.
    function weakClonesOn(uint256 id, uint256 trk, uint8 mode, uint16 n, uint32 seedBase)
        external
        returns (uint16 weakLast, uint16 weakWins)
    {
        uint256[] memory ids = new uint256[](4);
        for (uint256 i; i < 4; i++) ids[i] = id;
        uint8[] memory eps = new uint8[](4);
        eps[0] = 4; eps[1] = 4; eps[2] = 4; eps[3] = 12;
        for (uint32 r = 0; r < n; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = eps;
            cfg.seed = seedBase + r * 7919;
            cfg.contentionMode = mode;
            cfg.bo3Duels = true; // D16: production venue duel physics
            engine.runRace(address(this), ids, trk, cfg);
            (,,,,,, bytes memory rankIdx,,) = engine.getLastRace(address(this));
            if (uint8(rankIdx[3]) == 3) weakLast++;
            if (uint8(rankIdx[0]) == 3) weakWins++;
        }
    }

    /// WEAKLAST over 4 DISTINCT brains (entrant 3 weak at eps 12) — the
    /// original QuadSim baseline shape, needed for the SINGLE4 control:
    /// 4 same-policy CLONES on clustered starts livelock into 3+ conflicts
    /// per tick and overflow the engine's rps event buffer, which is sized
    /// for 2 duels/tick (QRaceEngine.sol:735, panic 0x32) — a real engine
    /// finding, worked around here with distinct brains + try/catch.
    function weakDistinctOn(uint256[4] memory ids4, uint256 trk, uint8 mode, uint16 n, uint32 seedBase)
        external
        returns (uint16 weakLast, uint16 weakWins, uint16 completed)
    {
        uint256[] memory ids = new uint256[](4);
        for (uint256 i; i < 4; i++) ids[i] = ids4[i];
        uint8[] memory eps = new uint8[](4);
        eps[0] = 4; eps[1] = 4; eps[2] = 4; eps[3] = 12;
        for (uint32 r = 0; r < n; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = eps;
            cfg.seed = seedBase + r * 7919;
            cfg.contentionMode = mode;
            cfg.bo3Duels = true; // D16: production venue duel physics
            try engine.runRace(address(this), ids, trk, cfg) {
                completed++;
                (,,,,,, bytes memory rankIdx,,) = engine.getLastRace(address(this));
                if (uint8(rankIdx[3]) == 3) weakLast++;
                if (uint8(rankIdx[0]) == 3) weakWins++;
            } catch {
                // rps buffer overflow on extreme pile-up ticks — skip the race
            }
        }
    }

    /// 2-car duel: `a` at eps epsA vs `b` at eps epsB, n races, alternating car
    /// order. Legacy contention (mode 0) + D16 bo3 — the 2-car money-venue physics.
    function duelOn(uint256 a, uint256 b, uint256 trk, uint8 epsA, uint8 epsB, uint16 n, uint32 seedBase)
        external
        returns (uint16 winsA)
    {
        uint256[] memory ids = new uint256[](2);
        uint8[] memory eps = new uint8[](2);
        for (uint32 r = 0; r < n; r++) {
            bool aFirst = r % 2 == 0;
            ids[0] = aFirst ? a : b; ids[1] = aFirst ? b : a;
            eps[0] = aFirst ? epsA : epsB; eps[1] = aFirst ? epsB : epsA;
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = eps;
            cfg.seed = seedBase + r * 7919;
            cfg.bo3Duels = true; // D16: production venue duel physics
            (uint8 rank,,) = engine.runRace(address(this), ids, trk, cfg);
            if ((rank == 0) == aFirst) winsA++;
        }
    }

    // ------------------------------------------------------------ shared runner

    /// Trains 6 brains, logs convergence + all-start finish, then (if >=4
    /// converge) equal-field fairness and weak-field skill at contentionMode=1.
    function runFourStart(string memory tag, uint256 trk, uint16 budget) internal {
        (,, uint16 par,,, bytes memory starts) = tm.getTrack(trk);
        console2.log(string.concat(
            "TRACK ", tag, " par=", vm.toString(par),
            " starts=", vm.toString(starts.length / 2),
            " equidistant=", tm.equidistantStarts(trk) ? "yes" : "no"
        ));
        uint256[6] memory ids = [
            uint256(uint256(keccak256(abi.encode(tag, "b", 0)))),
            uint256(keccak256(abi.encode(tag, "b", 1))),
            uint256(keccak256(abi.encode(tag, "b", 2))),
            uint256(keccak256(abi.encode(tag, "b", 3))),
            uint256(keccak256(abi.encode(tag, "b", 4))),
            uint256(keccak256(abi.encode(tag, "b", 5)))
        ];
        uint256 converged;
        uint256[4] memory field;
        uint256 fi;
        for (uint256 i; i < 6; i++) {
            this.trainOnB(ids[i], trk, budget, uint32(uint256(keccak256(abi.encode(tag, "s", i)))));
            (bool ok, uint16 maxSteps) = this.allStartsFinishOn(ids[i], trk, 4242);
            console2.log(string.concat(
                "BRAIN ", tag, " i=", vm.toString(i),
                " allStartsFinish=", ok ? "yes" : "no",
                " maxSteps=", vm.toString(maxSteps)
            ));
            if (ok) { converged++; if (fi < 4) field[fi++] = ids[i]; }
        }
        console2.log(string.concat("CONVERGED ", tag, " n=", vm.toString(converged), "/6"));
        if (fi < 4) { console2.log(string.concat("SKIP field ", tag, " (<4 converged)")); return; }

        // SLOT FAIRNESS (4 clones of field[0]): isolates D10 slot draw.
        FieldStats memory sf = this.slotFairnessOn(field[0], trk, par, 1, 200, 0xAAAA);
        console2.log(string.concat(
            "SLOTFAIR ", tag,
            " e0=", vm.toString(sf.wins[0]), " e1=", vm.toString(sf.wins[1]),
            " e2=", vm.toString(sf.wins[2]), " e3=", vm.toString(sf.wins[3]),
            " lateDuels=", vm.toString(sf.lateDuels), "/200 topTies=", vm.toString(sf.topTies)
        ));
        // BRAINSPREAD (4 distinct converged brains): skill/line-diversity signal.
        FieldStats memory st = this.equalFieldOn(field, trk, par, 1, 200, 0xDDDD);
        console2.log(string.concat(
            "BRAINSPREAD ", tag,
            " e0=", vm.toString(st.wins[0]), " e1=", vm.toString(st.wins[1]),
            " e2=", vm.toString(st.wins[2]), " e3=", vm.toString(st.wins[3]),
            " lateDuels=", vm.toString(st.lateDuels), "/200 topTies=", vm.toString(st.topTies)
        ));
        // WEAKLAST (clone-isolated): field[0] cloned, entrant 3 at eps 12.
        (uint16 weakLast, uint16 weakWins) = this.weakClonesOn(field[0], trk, 1, 200, 0xBBBB);
        console2.log(string.concat(
            "WEAKLAST ", tag,
            " weakLast=", vm.toString(weakLast), "/200 weakWins=", vm.toString(weakWins), "/200"
        ));
    }

    // ------------------------------------------------------------ tier tests

    function test_forge_QMFORK() public {
        (uint8 w, uint8 h, bytes memory t) = build(rowsQMFORK());
        runFourStart("QMFORK", tm.addTrack(w, h, t), 480);
    }

    function test_forge_QMGOO() public {
        (uint8 w, uint8 h, bytes memory t) = build(rowsQMGOO());
        runFourStart("QMGOO", tm.addTrack(w, h, t), 480);
    }

    function test_forge_QMFORK15() public {
        (uint8 w, uint8 h, bytes memory t) = build15(rowsQMFORK15());
        runFourStart("QMFORK15", tm.addTrack(w, h, t), 560);
    }

    function test_forge_QMGAUNT() public {
        (uint8 w, uint8 h, bytes memory t) = build(rowsQMGAUNT());
        runFourStart("QMGAUNT", tm.addTrack(w, h, t), 480);
    }

    /// Reference: the shipped QUADSTART-M under the SAME harness/seeds, so the
    /// candidates' weakLast is comparable to the ~41% baseline.
    function test_forge_QSM_reference() public {
        (uint8 w, uint8 h, bytes memory t) = TrackData.QUADSTARTM();
        runFourStart("QSM-REF", tm.addTrack(w, h, t), 480);
    }

    // ------------------------------------------------------------ 2-car venue

    function test_forge_TWINFORK() public {
        (uint8 w, uint8 h, bytes memory t) = build(rowsTWINFORK());
        runTwoStart("TWINFORK", tm.addTrack(w, h, t), 480);
    }

    /// Reference: the shipped TWINSTART under the same harness (D16 bo3 duel
    /// physics), so TWINFORK's numbers have a same-protocol baseline.
    function test_forge_TWIN_reference() public {
        (uint8 w, uint8 h, bytes memory t) = TrackData.TWINSTART();
        runTwoStart("TWIN-REF", tm.addTrack(w, h, t), 480);
    }

    function runTwoStart(string memory tag, uint256 trk, uint16 budget) internal {
        (,, uint16 par,,, bytes memory starts) = tm.getTrack(trk);
        console2.log(string.concat(
            "TRACK ", tag, " par=", vm.toString(par),
            " starts=", vm.toString(starts.length / 2),
            " equidistant=", tm.equidistantStarts(trk) ? "yes" : "no"
        ));
        // 6 brains, plain training (D13 rotates the 2 equidistant starts)
        uint256[6] memory ids;
        uint256[] memory conv = new uint256[](6);
        uint256 nc;
        for (uint256 i; i < 6; i++) {
            ids[i] = uint256(keccak256(abi.encode(tag, i)));
            this.trainOnB(ids[i], trk, budget, uint32(uint256(keccak256(abi.encode(tag, "s", i)))));
            (bool ok, uint16 ms) = this.allStartsFinishOn(ids[i], trk, 4242);
            console2.log(string.concat("BRAIN ", tag, " i=", vm.toString(i), " conv=", ok ? "yes" : "no", " maxSteps=", vm.toString(ms)));
            if (ok) conv[nc++] = ids[i];
        }
        console2.log(string.concat("CONVERGED ", tag, " n=", vm.toString(nc), "/6"));
        if (nc < 2) { console2.log(string.concat("SKIP ", tag, " duels (<2 converged)")); return; }
        // faster (eps4) vs slower (eps12) and equal (eps4/eps4) across converged pairs
        uint32 fastRaces; uint32 fastWins; uint32 eqRaces; uint32 eqWins;
        for (uint256 i; i < nc; i++) {
            for (uint256 j = i + 1; j < nc; j++) {
                uint16 fw = this.duelOn(conv[i], conv[j], trk, 4, 12, 60, uint32(uint256(keccak256(abi.encode(tag, "d", i, j)))));
                fastRaces += 60; fastWins += fw;
                uint16 ew = this.duelOn(conv[i], conv[j], trk, 4, 4, 60, uint32(uint256(keccak256(abi.encode(tag, "e", i, j)))));
                eqRaces += 60; eqWins += ew;
            }
        }
        console2.log(string.concat(
            "DUELS ", tag, " fasterWins=", vm.toString(fastWins), "/", vm.toString(fastRaces),
            " equalWins=", vm.toString(eqWins), "/", vm.toString(eqRaces)
        ));
    }

    // ------------------------------------------------------------ controls

    function test_control_SYMBARE() public {
        string[13] memory r = rowsSYMBARE();
        r[1]  = "#S####.####S#";
        r[6]  = "#.....F.....#";
        r[11] = "#S....#....S#";
        // fill placeholders to a clean unpainted pinwheel (paint -> plain road)
        r[0]  = "#############";
        r[2]  = "#.####.####.#";
        r[3]  = "#.####.####.#";
        r[4]  = "#.####.####.#";
        r[5]  = "#.####.####.#";
        r[7]  = "#.####.####.#";
        r[8]  = "#.####.####.#";
        r[9]  = "#.####.####.#";
        r[10] = "#.####.####.#";
        r[12] = "#############";
        (uint8 w, uint8 h, bytes memory t) = build(r);
        uint256 alias_ = Learnability.aliasPct(t, w, h);
        uint256 trk = tm.addTrack(w, h, t);
        (,, uint16 par,,, bytes memory starts) = tm.getTrack(trk);
        console2.log(string.concat(
            "CONTROL SYMBARE par=", vm.toString(par),
            " starts=", vm.toString(starts.length / 2),
            " equidistant=", tm.equidistantStarts(trk) ? "yes" : "no",
            " aliasPct=", vm.toString(alias_)
        ));
        uint256 converged;
        for (uint256 i; i < 6; i++) {
            uint256 id = uint256(keccak256(abi.encode("SYMBARE", i)));
            this.trainOnB(id, trk, 480, uint32(uint256(keccak256(abi.encode("SYMBARE-s", i)))));
            (bool ok, uint16 ms) = this.allStartsFinishOn(id, trk, 4242);
            console2.log(string.concat("BRAIN SYMBARE i=", vm.toString(i), " conv=", ok ? "yes" : "no", " maxSteps=", vm.toString(ms)));
            if (ok) converged++;
        }
        console2.log(string.concat("CONVERGED SYMBARE n=", vm.toString(converged), "/6 (control: expect duds)"));
    }

    /// Single-start 4-car field: LEGEND raced by a 3-good-1-weak field. Rule 2
    /// control — start-cell pile-up INVERTS skill (weakLast << 25%).
    function test_control_SINGLE4() public {
        (uint8 w, uint8 h, bytes memory t) = TrackData.LEGEND();
        uint256 trk = tm.addTrack(w, h, t);
        (,, uint16 par,,, bytes memory starts) = tm.getTrack(trk);
        console2.log(string.concat(
            "CONTROL SINGLE4=LEGEND par=", vm.toString(par),
            " starts=", vm.toString(starts.length / 2),
            " equidistant=", tm.equidistantStarts(trk) ? "yes" : "no"
        ));
        // 4 DISTINCT brains (clones livelock -> engine rps-buffer overflow;
        // see weakDistinctOn comment). Merit mode 1 like the tier candidates.
        uint256[4] memory field;
        for (uint256 i; i < 4; i++) {
            field[i] = uint256(keccak256(abi.encode("SINGLE4", i)));
            this.trainOnB(field[i], trk, 560, uint32(uint256(keccak256(abi.encode("SINGLE4-s", i)))));
        }
        (uint16 weakLast, uint16 weakWins, uint16 completed) = this.weakDistinctOn(field, trk, 1, 200, 0xCCCC);
        console2.log(string.concat(
            "WEAKLAST SINGLE4 weakLast=", vm.toString(weakLast),
            " weakWins=", vm.toString(weakWins),
            " completed=", vm.toString(completed),
            "/200 (control: expect weakLast << 50, skill inverted by start pile-up)"
        ));
    }

    // ------------------------------------------------------------ structure

    /// Cheap: add every candidate, log par / start-count / equidistance /
    /// aliasPct. Vets geometry before spending training budget.
    function test_structures() public {
        { (uint8 w, uint8 h, bytes memory t) = build(rowsQMFORK()); _struct("QMFORK", w, h, t); }
        { (uint8 w, uint8 h, bytes memory t) = build(rowsQMGOO()); _struct("QMGOO", w, h, t); }
        { (uint8 w, uint8 h, bytes memory t) = build15(rowsQMFORK15()); _struct("QMFORK15", w, h, t); }
        { (uint8 w, uint8 h, bytes memory t) = build(rowsQMGAUNT()); _struct("QMGAUNT", w, h, t); }
        { (uint8 w, uint8 h, bytes memory t) = build(rowsTWINFORK()); _struct("TWINFORK", w, h, t); }
        // shipped tracks for an aliasPct baseline (paint-textured symmetric
        // quads read HIGH on aliasPct yet converge — the metric under-credits paint)
        { (uint8 w, uint8 h, bytes memory t) = TrackData.QUADSTART(); _struct("QUADSTART(shipped)", w, h, t); }
        { (uint8 w, uint8 h, bytes memory t) = TrackData.QUADSTARTM(); _struct("QUADSTARTM(shipped)", w, h, t); }
        { (uint8 w, uint8 h, bytes memory t) = TrackData.TWINSTART(); _struct("TWINSTART(shipped)", w, h, t); }
        { (uint8 w, uint8 h, bytes memory t) = TrackData.LEGEND(); _struct("LEGEND(shipped)", w, h, t); }
    }

    function _struct(string memory tag, uint8 w, uint8 h, bytes memory t) internal {
        uint256 alias_ = Learnability.aliasPct(t, w, h);
        uint256 trk = tm.addTrack(w, h, t);
        (,, uint16 par,,, bytes memory starts) = tm.getTrack(trk);
        console2.log(string.concat(
            "STRUCT ", tag,
            " ", vm.toString(uint256(w)), "x", vm.toString(uint256(h)),
            " par=", vm.toString(par),
            " starts=", vm.toString(starts.length / 2),
            " equidistant=", tm.equidistantStarts(trk) ? "yes" : "no",
            " aliasPct=", vm.toString(alias_)
        ));
    }
}
