// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// EIGHT-PET VENUE CANDIDATES — research harness, not a regression test.
//
// Purpose-built 8-start equidistant tracks shaped to RESOLVE contention
// (no single-tile 8-way convergence — the EightPetSim DIAMOND lesson: that
// shape livelocks and costs 24.4M gas, over the 24M money ceiling) while
// staying SKILL-DISCRIMINATING (junction choices that reward trained brains).
//
// Engine facts the designs lean on (verified in EightPetSim + source):
//  - finish is detected on the LANDING tile only (QRaceEngine.applyTileEffects,
//    src/QRaceEngine.sol:592-601): a boost pad must land its hop ON the row.
//  - moves teleport `speed` cells, intermediates unchecked (calcNewPos:571-590).
//  - observations distinguish Wall/Sticky/Boost/Finish/Normal/Paint
//    (stateHash:296-310) — goo and boost are learnable signals; D9 note says
//    boost pads help exactly when they sit ON the racing line.
//  - sticky reward penalty is -5 (:972) => goo-dodge trains fast.
//  - QUADSTART direction-parity rule: opposite-direction halves get paint vs
//    road so mirrored segments don't alias into one state wanting two actions.
//
// Candidates:
//  A. GOOWEAVE  17x15  4+4 opposed 3-wide lanes, full finish row. Lane center
//     is a 4-goo trench (straight = 6 moves + 4 stalls = 10 ticks); side
//     columns are clean (7 ticks). Junction: dodge at the start cell.
//  B. BOOSTGLIDE 17x15 same skeleton; lane center walled at the fork, LEFT
//     column has a boost pad whose speed-3 hop lands exactly on the finish
//     row (5 ticks), RIGHT column is the naive clean route (7 ticks).
//  C. PAIRMERGE 17x12  8 one-wide shafts merge pairwise into 4 corridors,
//     each with its OWN finish tile (max 2 cars/corridor). Staggered paired
//     merges; mirror merge cells are naturally non-aliased (wall side flips).
//
// Bars (coordinator): gas(8-car worst of 6) < 15M; skill >= 35% finished-first
// and avg rank <= 3 (1 champ vs 7 weak, 12 rotated races); learnability:
// fresh tabular reaches 8/8 all-starts-finish within 600 solo D13 races.
//
// Run:  cd q-racing && FOUNDRY_PROFILE=sims forge test --match-contract EightPetVenueSim -vv

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";

contract EightPetVenueSim is Test {
    TrackManager tm;
    QRaceEngine engine;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
        vm.warp(1_800_000_000);
    }

    // ------------------------------------------------------------- authoring
    // Same char->tile map as TrackData._ch / TrackForge.ch.
    function _ch(bytes1 c) private pure returns (uint8 v) {
        if (c == "#") v = 0x11;         // wall
        else if (c == ".") v = 0x10;    // road
        else if (c == "S") v = 0x18;    // start
        else if (c == "F") v = 0x14;    // finish
        else if (c == "g") v = 0x12;    // goo (sticky)
        else if (c == "B") v = 0x30;    // boost (speed 3)
        else if (c == "p") v = 0x00;    // paint (road physics, distinct look)
        else revert("bad char");
    }

    function _build(uint8 w, uint8 h, string[] memory r) private pure returns (bytes memory tiles) {
        tiles = new bytes(uint256(w) * uint256(h));
        require(r.length == h, "rows");
        for (uint256 y; y < h; y++) {
            bytes memory b = bytes(r[y]);
            require(b.length == w, "rowlen");
            for (uint256 x; x < w; x++) tiles[y * w + x] = bytes1(_ch(b[x]));
        }
    }

    function _gooweave() internal returns (uint256 id) {
        string[] memory r = new string[](15);
        r[0]  = "#################";
        r[1]  = "#.S.#.S.#.S.#.S.#";
        r[2]  = "#.g.#.g.#.g.#.g.#";
        r[3]  = "#.g.#.g.#.g.#.g.#";
        r[4]  = "#.g.#.g.#.g.#.g.#";
        r[5]  = "#.g.#.g.#.g.#.g.#";
        r[6]  = "#...............#";
        r[7]  = "#FFFFFFFFFFFFFFF#";
        r[8]  = "#ppppppppppppppp#";
        r[9]  = "#pgp#pgp#pgp#pgp#";
        r[10] = "#pgp#pgp#pgp#pgp#";
        r[11] = "#pgp#pgp#pgp#pgp#";
        r[12] = "#pgp#pgp#pgp#pgp#";
        r[13] = "#pSp#pSp#pSp#pSp#";
        r[14] = "#################";
        id = tm.addTrack(17, 15, _build(17, 15, r));
    }

    function _boostglide() internal returns (uint256 id) {
        string[] memory r = new string[](15);
        r[0]  = "#################";
        r[1]  = "#.S.#.S.#.S.#.S.#";
        r[2]  = "#...#...#...#...#";
        r[3]  = "#...#...#...#...#";
        r[4]  = "#B#.#B#.#B#.#B#.#";
        r[5]  = "#...#...#...#...#";
        r[6]  = "#...............#";
        r[7]  = "#FFFFFFFFFFFFFFF#";
        r[8]  = "#ppppppppppppppp#";
        r[9]  = "#ppp#ppp#ppp#ppp#";
        r[10] = "#B#p#B#p#B#p#B#p#";
        r[11] = "#ppp#ppp#ppp#ppp#";
        r[12] = "#ppp#ppp#ppp#ppp#";
        r[13] = "#pSp#pSp#pSp#pSp#";
        r[14] = "#################";
        id = tm.addTrack(17, 15, _build(17, 15, r));
    }

    // ITERATION NOTE (v1 -> v2): v1 merged each pair into a 1-wide corridor
    // ("##.###.###.###.##" rows). It passed acceptance/learnability/skill but
    // FAILED the worst-case gas bar at 27.5M: 8 duds grinding the 100-tick cap
    // in 1-wide geometry duel constantly (every same-tile target is forced).
    // v2 keeps the paired-merge idiom but merges into a 3-WIDE box per pair
    // (side-by-side passing => far fewer forced duels) and adds a goo-slalom
    // junction pair (y5 clean-right, y7 clean-left) so line choice matters.
    function _pairmerge() internal returns (uint256 id) {
        string[] memory r = new string[](12);
        r[0]  = "#################";
        r[1]  = "#S#S#S#S#S#S#S#S#";
        r[2]  = "#.#.#.#.#.#.#.#.#";
        r[3]  = "#...#...#...#...#";
        r[4]  = "#...#...#...#...#";
        r[5]  = "#gg.#gg.#gg.#gg.#";
        r[6]  = "#...#...#...#...#";
        r[7]  = "#.gg#.gg#.gg#.gg#";
        r[8]  = "#...#...#...#...#";
        r[9]  = "#...#...#...#...#";
        r[10] = "#FFF#FFF#FFF#FFF#";
        r[11] = "#################";
        id = tm.addTrack(17, 12, _build(17, 12, r));
    }

    // ------------------------------------------------------------- harness
    function _evalCfg(uint32 seed, uint8[] memory eps) internal pure returns (QRaceEngine.RaceCfg memory cfg) {
        cfg.raceEps = eps;
        cfg.seed = seed;
        cfg.maxTicks = 100;
        cfg.contentionMode = 1; // merit-priority (money-race config)
        cfg.duelGame = 1;       // Lane Blotto
        cfg.alphaPpm = 100_000;
    }

    // solo D13-rotated training, `budget` races (seed walks arithmetically so
    // seed % 8 cycles every start slot round-robin).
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
            cfg.seed = seedBase + s * 137;
            cfg.alphaPpm = 100_000;
            engine.runRace(address(this), ids, track, cfg);
        }
    }

    /// 8 greedy clones of one brain — every start slot runs its corridor;
    /// returns how many of the 8 finish.
    function _allStartsFinish(uint256 track, uint256 id, uint32 seed) internal returns (uint256 finCount) {
        uint256[] memory ids = new uint256[](8);
        for (uint256 i; i < 8; i++) ids[i] = id;
        engine.runRace(address(this), ids, track, _evalCfg(seed, new uint8[](8)));
        (,,,,,,,, bytes memory fin) = engine.getLastRace(address(this));
        for (uint256 i; i < 8; i++) if (fin[i] != 0) finCount++;
    }

    /// learnability: train in chunks of 100 up to 600; report the first budget
    /// at which all 8 clone-starts finish (0 = never within 600).
    function _learnability(uint256 track, uint256 champ, uint32 seedBase) internal returns (uint16 budgetAtConverge) {
        for (uint16 chunk = 1; chunk <= 6; chunk++) {
            _train(track, champ, 100, seedBase + uint32(chunk) * 100_000);
            uint256 finCount = _allStartsFinish(track, champ, 0xF00D + uint32(chunk));
            console2.log("  learnability: budget", uint256(chunk) * 100);
            console2.log("  learnability: clone-starts finishing /8", finCount);
            if (finCount == 8 && budgetAtConverge == 0) budgetAtConverge = chunk * 100;
        }
    }

    /// gas: 8 pets briefly trained (100 each), worst of 6 eval seeds at n=4 and n=8.
    function _gas(uint256 track, uint32 seedBase)
        internal
        returns (uint256 g4, uint256 t4, uint256 g8, uint256 t8)
    {
        for (uint256 i; i < 8; i++) _train(track, _pid(track, i), 100, seedBase + uint32(i) * 331);
        (g4,, t4) = _gasAt(track, 4);
        (g8,, t8) = _gasAt(track, 8);
    }

    function _gasAt(uint256 track, uint256 n)
        internal
        returns (uint256 worstGas, uint256 ticksAtWorst, uint256 gasPerTick)
    {
        for (uint32 sd = 1; sd <= 6; sd++) {
            uint256[] memory ids = new uint256[](n);
            for (uint256 i; i < n; i++) ids[i] = _pid(track, i);
            uint8[] memory eps = new uint8[](n);
            for (uint256 i; i < n; i++) eps[i] = 6;
            uint256 g0 = gasleft();
            engine.runRace(address(this), ids, track, _evalCfg(sd * 7919, eps));
            uint256 used = g0 - gasleft();
            (,, uint16 ticks,,,,,,) = engine.getLastRace(address(this));
            if (used > worstGas) {
                worstGas = used;
                ticksAtWorst = ticks;
                gasPerTick = ticks == 0 ? used : used / ticks;
            }
        }
    }

    /// skill: champ (already trained to 600 by _learnability) vs 7 fresh weak,
    /// 12 races over rotating slot-shuffle seeds.
    function _skill(uint256 track, uint256 champ) internal returns (uint256 wins, uint256 finishes, uint256 rankSum) {
        for (uint32 r = 0; r < 12; r++) {
            uint256[] memory ids = new uint256[](8);
            ids[0] = champ;
            for (uint256 i = 1; i < 8; i++) ids[i] = uint256(keccak256(abi.encodePacked("weak", track, r, i)));
            uint8[] memory eps = new uint8[](8);
            eps[0] = 2;
            for (uint256 i = 1; i < 8; i++) eps[i] = 55;
            (uint8 rank, bool fin,) = engine.runRace(address(this), ids, track, _evalCfg(7 + r * 9973, eps));
            if (fin) finishes++;
            if (rank == 0) wins++;
            rankSum += rank;
        }
    }

    /// TRUE worst-case venue gas: 8 fresh untrained nervous cars — nobody
    /// finishes, the race grinds the full 100-tick cap with whatever
    /// contention the geometry admits (the DIAMOND failure mode).
    function _gasWorstCase(uint256 track, uint16 maxTicks) internal returns (uint256 worstGas, uint256 ticksAtWorst) {
        for (uint32 sd = 1; sd <= 6; sd++) {
            uint256[] memory ids = new uint256[](8);
            for (uint256 i; i < 8; i++) ids[i] = uint256(keccak256(abi.encodePacked("dud", track, sd, i)));
            uint8[] memory eps = new uint8[](8);
            for (uint256 i; i < 8; i++) eps[i] = 60;
            QRaceEngine.RaceCfg memory cfg = _evalCfg(sd * 6007, eps);
            cfg.maxTicks = maxTicks;
            uint256 g0 = gasleft();
            engine.runRace(address(this), ids, track, cfg);
            uint256 used = g0 - gasleft();
            (,, uint16 ticks,,,,,,) = engine.getLastRace(address(this));
            if (used > worstGas) { worstGas = used; ticksAtWorst = ticks; }
        }
    }

    /// harder skill read: champ (600) vs 7 SEMI-trained rivals (100 races each,
    /// the _gas pets) — discrimination among trained brains, not vs random walk.
    function _skillVsTrained(uint256 track, uint256 champ)
        internal
        returns (uint256 wins, uint256 rankSum)
    {
        for (uint32 r = 0; r < 12; r++) {
            uint256[] memory ids = new uint256[](8);
            ids[0] = champ;
            for (uint256 i = 1; i < 8; i++) ids[i] = _pid(track, i - 1); // 100-race semis
            uint8[] memory eps = new uint8[](8);
            for (uint256 i; i < 8; i++) eps[i] = 4; // all near-greedy
            (uint8 rank,,) = engine.runRace(address(this), ids, track, _evalCfg(13 + r * 7919, eps));
            if (rank == 0) wins++;
            rankSum += rank;
        }
    }

    function _pid(uint256 track, uint256 i) internal pure returns (uint256) {
        return uint256(keccak256(abi.encodePacked("venue8", track, i)));
    }

    // full candidate evaluation, grouped logs
    function _evaluate(string memory name, uint256 track, uint32 seedBase) internal {
        (,, uint16 par,,, bytes memory starts) = tm.getTrack(track);
        bool eq = tm.equidistantStarts(track);
        console2.log("=== CANDIDATE", name);
        console2.log("numStarts", starts.length / 2);
        console2.log("par", par);
        console2.log("equidistant", eq);
        assertEq(starts.length / 2, 8, "8 starts");
        assertTrue(eq, "equidistant");

        uint256 champ = uint256(keccak256(abi.encodePacked("champ", track)));
        uint16 conv = _learnability(track, champ, seedBase);
        console2.log("LEARNABILITY: budget to 8/8 all-starts (0=fail<=600)", conv);

        (uint256 g4, uint256 t4, uint256 g8, uint256 t8) = _gas(track, seedBase + 77);
        console2.log("GAS 4-car worst/race", g4);
        console2.log("GAS 4-car per tick", t4);
        console2.log("GAS 8-car worst/race", g8);
        console2.log("GAS 8-car per tick", t8);
        console2.log("GAS bar <15M passed", g8 < 15_000_000);

        (uint256 wg, uint256 wt) = _gasWorstCase(track, 100);
        console2.log("GAS worst-case (8 duds, tick-cap grind)", wg);
        console2.log("GAS worst-case ticks", wt);
        console2.log("GAS worst-case <15M passed", wg < 15_000_000);
        if (wg >= 15_000_000) {
            // venue-side mitigation: cap the race length (par is 6-10; 60 ticks
            // is generous). Measure the dud-grind under the capped config.
            (uint256 wg60,) = _gasWorstCase(track, 60);
            console2.log("GAS worst-case at venue maxTicks=60", wg60);
            console2.log("GAS capped <15M passed", wg60 < 15_000_000);
        }

        (uint256 wins, uint256 fins, uint256 rankSum) = _skill(track, champ);
        console2.log("SKILL champ finished-first /12 (bar >=5 i.e. 35%)", wins);
        console2.log("SKILL champ finished-at-all /12", fins);
        console2.log("SKILL champ avg rank x100 (bar <=300)", rankSum * 100 / 12);

        (uint256 tw, uint256 trs) = _skillVsTrained(track, champ);
        console2.log("SKILL-vs-SEMIS champ finished-first /12 (rand ~1.5)", tw);
        console2.log("SKILL-vs-SEMIS champ avg rank x100", trs * 100 / 12);
    }

    function test_A_GOOWEAVE() public {
        _evaluate("A GOOWEAVE", _gooweave(), 11_000);
    }

    function test_B_BOOSTGLIDE() public {
        _evaluate("B BOOSTGLIDE", _boostglide(), 22_000);
    }

    function test_C_PAIRMERGE() public {
        _evaluate("C PAIRMERGE", _pairmerge(), 33_000);
    }
}
