// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// EIGHT-PET FEASIBILITY PROBE — research harness, not a regression test.
//
// Owner wants competition modes with more players ("an 8 pet deathmatch or an
// 8 pet race"). This measures whether the engine, the track model, gas, and
// skill-preservation hold at n=8. Measurement only.
//
// Findings answered here (see the returned verdict):
//  1. Engine limits: QRaceEngine.runRace already `require(n>=1 && n<=8)`
//     (QRaceEngine.sol:1086); the contention/RPS buffer is sized n-1
//     conflicts/tick (QRaceEngine.sol:1145). This suite empirically confirms
//     an 8-clone convergence race does NOT revert (panic 0x32) — the buffer
//     scales.
//  2. Track: an 8-start EQUIDISTANT track (DIAMOND, par 4) is authored as test
//     data and TrackManager accepts + BFS-validates it.
//  3. Gas: 4-car vs 8-car, per race and per tick, eval mode, on the same track.
//  4. Skill: 1 well-trained + 7 weak, 12 eval races over rotating slot seeds —
//     does the strong brain still finish first?
//
// DIAMOND: 11x11 open room, border walls, single center finish at (5,5), and 8
// start cells all at Manhattan distance 4 from the finish. Open interior => BFS
// distance == Manhattan == 4 for every start (equidistant) AND every car races
// toward the SAME finish tile => maximum convergence/contention at n=8.
//
// Run:  cd q-racing && FOUNDRY_PROFILE=sims forge test --match-contract EightPetSim -vv

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";

contract EightPetSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256 diamond;   // pathological: single center finish => 8-way convergence livelock
    uint256 open8;     // resolving: full finish row => races finish, skill readable

    uint8 constant WALL = 0x11;
    uint8 constant ROAD = 0x10;
    uint8 constant START = 0x18;
    uint8 constant FINISH = 0x14;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
        diamond = tm.addTrack(11, 11, _diamond());
        open8 = tm.addTrack(13, 15, _open8());
        vm.warp(1_800_000_000);
    }

    // 13x15 open room; finish = the entire middle row (row 7). 4 starts on
    // row 1, 4 on row 13, all at BFS distance 6 (straight down/up) => equidistant
    // par 6. A finish ROW (not a single tile) lets cars finish in parallel, so
    // the field resolves instead of gridlocking; open interior keeps navigation
    // skill meaningful and admits moderate approach contention.
    function _open8() internal pure returns (bytes memory t) {
        uint256 W = 13;
        uint256 H = 15;
        t = new bytes(W * H);
        for (uint256 y; y < H; y++) {
            for (uint256 x; x < W; x++) {
                bool border = x == 0 || y == 0 || x == W - 1 || y == H - 1;
                t[y * W + x] = bytes1(border ? WALL : ROAD);
            }
        }
        for (uint256 x = 1; x < W - 1; x++) t[7 * W + x] = bytes1(FINISH); // finish row
        uint8[4] memory cols = [uint8(2), 5, 7, 10];
        for (uint256 i; i < 4; i++) {
            t[1 * W + uint256(cols[i])] = bytes1(START);       // top row (dist 6)
            t[13 * W + uint256(cols[i])] = bytes1(START);      // bottom row (dist 6)
        }
    }

    // 11x11 open room; border wall, interior road, finish at (5,5), 8 starts at
    // Manhattan distance 4: (5,1)(5,9)(1,5)(9,5)(3,3)(7,3)(3,7)(7,7).
    function _diamond() internal pure returns (bytes memory t) {
        uint256 W = 11;
        uint256 H = 11;
        t = new bytes(W * H);
        for (uint256 y; y < H; y++) {
            for (uint256 x; x < W; x++) {
                bool border = x == 0 || y == 0 || x == W - 1 || y == H - 1;
                t[y * W + x] = bytes1(border ? WALL : ROAD);
            }
        }
        t[5 * W + 5] = bytes1(FINISH);
        uint8[2][8] memory s =
            [[uint8(5), 1], [uint8(5), 9], [uint8(1), 5], [uint8(9), 5], [uint8(3), 3], [uint8(7), 3], [uint8(3), 7], [uint8(7), 7]];
        for (uint256 i; i < 8; i++) t[uint256(s[i][1]) * W + uint256(s[i][0])] = bytes1(START);
    }

    // ---- config helpers --------------------------------------------------

    function _evalCfg(uint32 seed, uint8[] memory eps) internal pure returns (QRaceEngine.RaceCfg memory cfg) {
        cfg.raceEps = eps;         // per-car nerves; length == n
        cfg.seed = seed;
        cfg.maxTicks = 100;
        cfg.contentionMode = 1;    // merit-priority (money-race config)
        cfg.duelGame = 1;          // Lane Blotto
        cfg.alphaPpm = 100_000;
        // training defaults false => eval / frozen-brain path (money races)
    }

    function _train(uint256 track, uint256 id, uint16 budget, uint32 seedBase) internal {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 s = 0; s < budget; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            uint256 drop = uint256(s) * 8 / 10;
            cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.seed = seedBase + s * 137; // arithmetic walk => D13 rotation cycles all 8 slots
            cfg.alphaPpm = 100_000;
            engine.runRace(address(this), ids, track, cfg);
        }
    }

    // ==================================================================== Q2
    function test_Q2_track_acceptance() public view {
        (uint8 w, uint8 h, uint16 fastest,,, bytes memory starts) = engine_getTrack();
        assertEq(w, 11);
        assertEq(h, 11);
        uint256 numStarts = starts.length / 2;
        console2.log("DIAMOND numStarts", numStarts);
        console2.log("DIAMOND par (fastestTickTime)", fastest);
        console2.log("DIAMOND equidistant", tm.equidistantStarts(diamond));
        assertEq(numStarts, 8, "must have 8 starts");
        assertEq(fastest, 4, "par 4");
        assertTrue(tm.equidistantStarts(diamond), "all 8 starts must be equidistant");

        (,, uint16 f2,,, bytes memory st2) = tm.getTrack(open8);
        console2.log("OPEN8 numStarts", st2.length / 2);
        console2.log("OPEN8 par", f2);
        console2.log("OPEN8 equidistant", tm.equidistantStarts(open8));
        assertEq(st2.length / 2, 8, "open8 must have 8 starts");
        assertTrue(tm.equidistantStarts(open8), "open8 starts must be equidistant");
    }

    function engine_getTrack()
        internal
        view
        returns (uint8 w, uint8 h, uint16 fastest, bytes memory tiles, bytes memory progress, bytes memory starts)
    {
        return tm.getTrack(diamond);
    }

    // ==================================================================== Q1
    // 8 identical clones converge on the single center finish => the collision
    // loop marks many contentions/tick. If the rps buffer under-sizes, this
    // panics 0x32. Passing == buffer scales to n=8.
    function test_Q1_buffer_scales_to_8_clones() public {
        uint256 maxTicks;
        for (uint32 sd = 1; sd <= 8; sd++) {
            uint256[] memory ids = new uint256[](8);
            for (uint256 i; i < 8; i++) ids[i] = 0xC10E; // SAME id => identical policy => max pile-up
            uint8[] memory eps = new uint8[](8); // all greedy => deterministic convergence
            engine.runRace(address(this), ids, diamond, _evalCfg(sd * 7919, eps));
            (,, uint16 ticks,,,,,,) = engine.getLastRace(address(this));
            if (ticks > maxTicks) maxTicks = ticks;
        }
        // Also the heavier training path (Q-writes) with clones.
        for (uint32 sd = 1; sd <= 4; sd++) {
            uint256[] memory ids = new uint256[](8);
            for (uint256 i; i < 8; i++) ids[i] = 0xC10E;
            QRaceEngine.RaceCfg memory cfg = _evalCfg(sd * 104729, new uint8[](0));
            cfg.training = true;
            cfg.epsPct = 30;
            engine.runRace(address(this), ids, diamond, cfg);
        }
        console2.log("8-clone convergence: no revert; max ticks", maxTicks);
        assertTrue(true);
    }

    // ==================================================================== Q3
    // Two gas reads: the DIAMOND (single-finish => 8-way livelock to 100 ticks,
    // the pessimistic contention ceiling) and OPEN8 (a resolving track => the
    // realistic money-race cost).
    function test_Q3_gas_4_vs_8() public {
        for (uint256 i; i < 8; i++) {
            _train(diamond, _petId(i), 100, uint32(1000 + i * 331));
            _train(open8, _petId(i), 100, uint32(5000 + i * 331));
        }

        (uint256 dg4, uint256 dt4, uint256 dk4) = _measure(diamond, 4);
        (uint256 dg8, uint256 dt8, uint256 dk8) = _measure(diamond, 8);
        (uint256 og4, uint256 ot4, uint256 ok4) = _measure(open8, 4);
        (uint256 og8, uint256 ot8, uint256 ok8) = _measure(open8, 8);

        console2.log("=== DIAMOND (single-finish, livelock ceiling) ===");
        console2.log("4-car worst gas/race", dg4);
        console2.log("4-car gas/tick", dk4);
        console2.log("4-car ticks@worst", dt4);
        console2.log("8-car worst gas/race", dg8);
        console2.log("8-car gas/tick", dk8);
        console2.log("8-car ticks@worst", dt8);
        console2.log("=== OPEN8 (resolving, realistic) ===");
        console2.log("4-car worst gas/race", og4);
        console2.log("4-car gas/tick", ok4);
        console2.log("4-car ticks@worst", ot4);
        console2.log("8-car worst gas/race", og8);
        console2.log("8-car gas/tick", ok8);
        console2.log("8-car ticks@worst", ot8);
        console2.log("24M ceiling headroom, DIAMOND 8-car (NEG = OVER budget)", int256(24_000_000) - int256(dg8));
        console2.log("24M ceiling headroom, OPEN8 8-car", int256(24_000_000) - int256(og8));
        if (dg8 >= 24_000_000) {
            console2.log("WARN: 8-car single-finish livelock EXCEEDS the 24M money-race ceiling");
        }
        // The REALISTIC (resolving-track) 8-car race must fit the ceiling.
        assertLt(og8, 24_000_000, "8-car realistic race must fit the 24M money-race ceiling");
    }

    // worst gas over 6 seeds + tick count + gas/tick from the worst race.
    function _measure(uint256 track, uint256 n)
        internal
        returns (uint256 worstGas, uint256 ticksAtWorst, uint256 gasPerTick)
    {
        for (uint32 sd = 1; sd <= 6; sd++) {
            uint256[] memory ids = new uint256[](n);
            for (uint256 i; i < n; i++) ids[i] = _petId(i);
            uint8[] memory eps = new uint8[](n);
            for (uint256 i; i < n; i++) eps[i] = 6; // near-greedy eval
            QRaceEngine.RaceCfg memory cfg = _evalCfg(sd * 7919, eps);
            uint256 g0 = gasleft();
            engine.runRace(address(this), ids, track, cfg);
            uint256 used = g0 - gasleft();
            (,, uint16 ticks,,,,,,) = engine.getLastRace(address(this));
            if (used > worstGas) {
                worstGas = used;
                ticksAtWorst = ticks;
                gasPerTick = ticks == 0 ? used : used / ticks;
            }
        }
    }

    // ==================================================================== Q4
    // Skill preservation measured on OPEN8 (the resolving track — on the diamond
    // NOBODY finishes, so it can't read skill). 1 well-trained champ (subject)
    // vs 7 weak untrained brains, 12 eval races over rotating slot seeds.
    // Random baseline for finishing first in an 8-car field = 1/8 (12.5%).
    function test_Q4_skill_preservation_8() public {
        uint256 champ = _petId(100);
        _train(open8, champ, 300, 42); // heavy budget: D13 rotation trains all 8 start slots

        uint256 wins;
        uint256 finishes;
        uint256 rankSum;
        for (uint32 r = 0; r < 12; r++) {
            uint256[] memory ids = new uint256[](8);
            ids[0] = champ;
            for (uint256 i = 1; i < 8; i++) ids[i] = uint256(keccak256(abi.encodePacked("weak", r, i))); // fresh untrained
            uint8[] memory eps = new uint8[](8);
            eps[0] = 2;                                   // champ near-greedy
            for (uint256 i = 1; i < 8; i++) eps[i] = 55;  // weak = nervous random-walkers
            // seed varies per race => D10 slot shuffle draws a different start
            // slot for the champ each race (the field-position-invert check).
            (uint8 rank, bool fin,) = engine.runRace(address(this), ids, open8, _evalCfg(7 + r * 9973, eps));
            if (fin) finishes++;
            if (rank == 0) wins++;
            rankSum += rank;
        }
        console2.log("OPEN8: champ finished-first / 12 (rand baseline ~1.5)", wins);
        console2.log("OPEN8: champ finished-at-all / 12", finishes);
        console2.log("OPEN8: champ avg finishing rank x10 (0=first,7=last)", rankSum * 10 / 12);
    }

    function _petId(uint256 i) internal pure returns (uint256) {
        return uint256(keccak256(abi.encodePacked("pet8", i)));
    }
}
