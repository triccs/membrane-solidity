// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";

/// Post-lever worst-case gas probe. Runs as a `forge script` so it does not
/// depend on test/ compiling. Builds a perfect backtracker maze (realistic
/// corridors that funnel cars -> contention, like the shipped tier tracks) at
/// any odd size, then measures the cold worst-case 4-car race, max over seeds,
/// for training and non-training. Fresh engine per point => cold storage.
contract GasProbe is Script {
    uint8 constant WALL = 0x11;
    uint8 constant ROAD = 0x10;
    uint8 constant START = 0x18;
    uint8 constant FINISH = 0x14;

    // recursive-backtracker perfect maze on odd cells
    function _maze(uint8 w, uint8 h, uint32 seed) internal pure returns (bytes memory t) {
        uint256 W = w; uint256 H = h;
        t = new bytes(W * H);
        for (uint256 i; i < t.length; i++) t[i] = bytes1(WALL);
        // DFS carve
        uint256 cap = W * H;
        uint256[] memory stx = new uint256[](cap);
        uint256[] memory sty = new uint256[](cap);
        uint256 sp;
        uint256 cx = 1; uint256 cy = 1;
        t[cy * W + cx] = bytes1(ROAD);
        stx[sp] = cx; sty[sp] = cy; sp++;
        uint32 rng = seed == 0 ? 1 : seed;
        while (sp > 0) {
            cx = stx[sp - 1]; cy = sty[sp - 1];
            // collect unvisited neighbors 2 away
            uint8[4] memory dirs; uint256 nd;
            if (cy >= 3 && uint8(t[(cy - 2) * W + cx]) == WALL) dirs[nd++] = 0;
            if (cy + 2 < H - 0 && cy + 2 <= H - 2 && uint8(t[(cy + 2) * W + cx]) == WALL) dirs[nd++] = 1;
            if (cx >= 3 && uint8(t[cy * W + cx - 2]) == WALL) dirs[nd++] = 2;
            if (cx + 2 <= W - 2 && uint8(t[cy * W + cx + 2]) == WALL) dirs[nd++] = 3;
            if (nd == 0) { sp--; continue; }
            unchecked { rng = rng * 1103515245 + 12345; }
            uint8 d = dirs[rng % nd];
            uint256 nx = cx; uint256 ny = cy;
            if (d == 0) { ny = cy - 2; t[(cy - 1) * W + cx] = bytes1(ROAD); }
            else if (d == 1) { ny = cy + 2; t[(cy + 1) * W + cx] = bytes1(ROAD); }
            else if (d == 2) { nx = cx - 2; t[cy * W + cx - 1] = bytes1(ROAD); }
            else { nx = cx + 2; t[cy * W + cx + 1] = bytes1(ROAD); }
            t[ny * W + nx] = bytes1(ROAD);
            stx[sp] = nx; sty[sp] = ny; sp++;
        }
        // braid/open: knock out ~28% of interior walls so corridors are 1-2 wide
        // like the shipped braided tracks (a perfect 1-wide maze over-funnels).
        for (uint256 y = 1; y + 1 < H; y++) {
            for (uint256 x = 1; x + 1 < W; x++) {
                if (uint8(t[y * W + x]) != WALL) continue;
                unchecked { rng = rng * 1103515245 + 12345; }
                if (rng % 100 < 28) t[y * W + x] = bytes1(ROAD);
            }
        }
        // finish at the CENTER; 4 starts SPREAD to the four corners, like the
        // shipped 4-start tracks (QUADSTART) — cars converge only near the
        // finish, the realistic contention profile (not a corner pile-up).
        uint256 cxf = (W / 2) | 1; uint256 cyf = (H / 2) | 1; // odd => carved
        t[cyf * W + cxf] = bytes1(FINISH);
        uint256 hi_x = (W - 2) % 2 == 1 ? W - 2 : W - 3;
        uint256 hi_y = (H - 2) % 2 == 1 ? H - 2 : H - 3;
        t[1 * W + 1] = bytes1(START);
        t[1 * W + hi_x] = bytes1(START);
        t[hi_y * W + 1] = bytes1(START);
        t[hi_y * W + hi_x] = bytes1(START);
    }

    address constant OP = address(0xB0B);

    function _measure(uint8 w, uint8 h, uint16 ticks, bool training)
        internal returns (uint256 maxGas, uint16 tkAtMax)
    {
        for (uint32 sd = 1; sd <= 5; sd++) {
            TrackManager tm = new TrackManager();
            QRaceEngine engine = new QRaceEngine(tm);
            engine.setGame(OP);
            uint256 id;
            try tm.addTrack(w, h, _maze(w, h, uint32(uint256(keccak256(abi.encodePacked(sd, w)))))) returns (uint256 tid) { id = tid; }
            catch { continue; }
            uint256[] memory ids = new uint256[](4);
            for (uint256 i; i < 4; i++) ids[i] = uint256(keccak256(abi.encodePacked("brain", i, sd, w)));
            uint8[] memory eps = new uint8[](4);
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = training; cfg.epsPct = training ? 50 : 0; cfg.raceEps = eps;
            cfg.maxTicks = ticks; cfg.seed = sd * 7919; cfg.contentionMode = 1;
            cfg.duelGame = 1; cfg.alphaPpm = 100_000;
            uint256 g0 = gasleft();
            (,, uint16 st) = engine.runRace(OP, ids, id, cfg);
            uint256 used = g0 - gasleft();
            if (used > maxGas) { maxGas = used; tkAtMax = st; }
        }
    }

    /// typical/warm: second identical race on the same engine (storage warm)
    function _warm(uint8 w, uint8 h, uint16 ticks, bool training) internal returns (uint256) {
        TrackManager tm = new TrackManager();
        QRaceEngine engine = new QRaceEngine(tm);
        engine.setGame(OP);
        uint256 id = tm.addTrack(w, h, _maze(w, h, uint32(uint256(keccak256(abi.encodePacked(uint32(9), w))))));
        uint256[] memory ids = new uint256[](4);
        for (uint256 i; i < 4; i++) ids[i] = uint256(keccak256(abi.encodePacked("brainW", i, w)));
        uint8[] memory eps = new uint8[](4);
        QRaceEngine.RaceCfg memory cfg;
        cfg.training = training; cfg.epsPct = training ? 50 : 0; cfg.raceEps = eps;
        cfg.maxTicks = ticks; cfg.seed = 4242; cfg.contentionMode = 1; cfg.duelGame = 1; cfg.alphaPpm = 100_000;
        engine.runRace(OP, ids, id, cfg); // warm-up
        uint256 g0 = gasleft();
        engine.runRace(OP, ids, id, cfg);
        return g0 - gasleft();
    }

    function run() external {
        vm.startPrank(OP);
        uint8[8] memory sizes = [uint8(11), 13, 15, 21, 27, 31, 37, 41];
        console2.log("=== NON-TRAINING 4-car COLD worst / TRAINING COLD worst, t=100 (cells, ntGas, trGas) ===");
        for (uint256 i; i < sizes.length; i++) {
            (uint256 gnt,) = _measure(sizes[i], sizes[i], 100, false);
            (uint256 gtr,) = _measure(sizes[i], sizes[i], 100, true);
            console2.log("cells", uint256(sizes[i]) * sizes[i]);
            console2.log("  nt", gnt);
            console2.log("  tr", gtr);
        }
        console2.log("=== TYPICAL WARM 4-car, t=100 (nt, tr) at 21x21 ===");
        console2.log("  nt", _warm(21, 21, 100, false));
        console2.log("  tr", _warm(21, 21, 100, true));
        console2.log("=== TICK SLOPE at 31x31 (nt / tr) ===");
        uint16[4] memory tks = [uint16(40), 60, 80, 100];
        for (uint256 i; i < tks.length; i++) {
            (uint256 gnt,) = _measure(31, 31, tks[i], false);
            (uint256 gtr,) = _measure(31, 31, tks[i], true);
            console2.log("ticks", tks[i]);
            console2.log("  nt", gnt);
            console2.log("  tr", gtr);
        }
        console2.log("=== addTrack (publish) gas vs cells (91/128 measured pre-gate: 37.4M/75.3M) ===");
        uint8[3] memory pub = [uint8(31), 45, 64];
        for (uint256 i; i < pub.length; i++) {
            TrackManager tm = new TrackManager();
            bytes memory mz = _maze(pub[i], pub[i], 12345);
            uint256 g0 = gasleft();
            tm.addTrack(pub[i], pub[i], mz);
            console2.log("cells", uint256(pub[i]) * pub[i]);
            console2.log("  addTrack gas", g0 - gasleft());
        }
        console2.log("=== race on 64x64 (cap = 4096 cells), 4-car t=100 ===");
        (uint256 gc,) = _measure(64, 64, 100, true);
        console2.log("  cold train gas", gc);
        _calibration();
    }

    /// Same scenario as the pre-lever baseline runs (4 distinct cold brains,
    /// training eps 50, max over 4 seeds, shipped PRO/LEGEND corridor tracks,
    /// plus a warm second race) so per-lever deltas are apples-to-apples.
    function _calibration() internal {
        console2.log("=== CALIBRATION vs pre-lever baseline (PRO/LEGEND, distinct brains) ===");
        console2.log("PRO 11x11 t100 cold-train worst", _real(11, 11, _pro(), true));
        console2.log("LEGEND 13x13 t100 cold-train worst", _real(13, 13, _legend(), true));
        console2.log("PRO 11x11 t100 cold-NONtrain worst (eps0 adversarial)", _real(11, 11, _pro(), false));
        console2.log("LEGEND 13x13 t100 cold-NONtrain worst (eps0 adversarial)", _real(13, 13, _legend(), false));
        console2.log("PRO 11x11 t100 cold-NONtrain worst (eps3 production)", _realEps(11, 11, _pro(), 3));
        console2.log("LEGEND 13x13 t100 cold-NONtrain worst (eps3 production)", _realEps(13, 13, _legend(), 3));
        console2.log("SOLO train PRO (product training path)", _solo());
        TrackManager tm = new TrackManager();
        QRaceEngine engine = new QRaceEngine(tm);
        engine.setGame(OP);
        uint256 id = tm.addTrack(11, 11, _pro());
        uint256[] memory ids = new uint256[](4);
        for (uint256 i; i < 4; i++) ids[i] = uint256(keccak256(abi.encodePacked("brain", i, uint32(1))));
        uint8[] memory eps = new uint8[](4);
        QRaceEngine.RaceCfg memory cfg;
        cfg.training = true; cfg.epsPct = 50; cfg.raceEps = eps; cfg.maxTicks = 100;
        cfg.seed = 7919; cfg.contentionMode = 1; cfg.duelGame = 1; cfg.alphaPpm = 100_000;
        engine.runRace(OP, ids, id, cfg);
        uint256 g0 = gasleft();
        engine.runRace(OP, ids, id, cfg);
        console2.log("PRO 11x11 t100 WARM second race", g0 - gasleft());
    }

    /// solo cold training race on PRO — the product's per-training-race cost
    function _solo() internal returns (uint256) {
        TrackManager tm = new TrackManager();
        QRaceEngine engine = new QRaceEngine(tm);
        engine.setGame(OP);
        uint256 id = tm.addTrack(11, 11, _pro());
        uint256[] memory ids = new uint256[](1);
        ids[0] = 777;
        QRaceEngine.RaceCfg memory cfg;
        cfg.training = true; cfg.epsPct = 50; cfg.decay = true;
        cfg.raceEps = new uint8[](0); cfg.seed = 4242; cfg.alphaPpm = 100_000;
        uint256 g0 = gasleft();
        engine.runRace(OP, ids, id, cfg);
        return g0 - gasleft();
    }

    /// non-training with per-car race eps (the production venue shape)
    function _realEps(uint8 w, uint8 h, bytes memory tiles, uint8 epsAll) internal returns (uint256 maxGas) {
        for (uint32 sd = 1; sd <= 4; sd++) {
            TrackManager tm = new TrackManager();
            QRaceEngine engine = new QRaceEngine(tm);
            engine.setGame(OP);
            uint256 id = tm.addTrack(w, h, tiles);
            uint256[] memory ids = new uint256[](4);
            for (uint256 i; i < 4; i++) ids[i] = uint256(keccak256(abi.encodePacked("brain", i, sd)));
            uint8[] memory eps = new uint8[](4);
            for (uint256 i; i < 4; i++) eps[i] = epsAll;
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = false; cfg.raceEps = eps;
            cfg.maxTicks = 100; cfg.seed = sd * 7919; cfg.contentionMode = 1;
            cfg.duelGame = 1; cfg.alphaPpm = 100_000;
            uint256 g0 = gasleft();
            engine.runRace(OP, ids, id, cfg);
            uint256 used = g0 - gasleft();
            if (used > maxGas) maxGas = used;
        }
    }

    function _real(uint8 w, uint8 h, bytes memory tiles, bool training) internal returns (uint256 maxGas) {
        for (uint32 sd = 1; sd <= 4; sd++) {
            TrackManager tm = new TrackManager();
            QRaceEngine engine = new QRaceEngine(tm);
            engine.setGame(OP);
            uint256 id = tm.addTrack(w, h, tiles);
            uint256[] memory ids = new uint256[](4);
            for (uint256 i; i < 4; i++) ids[i] = uint256(keccak256(abi.encodePacked("brain", i, sd)));
            uint8[] memory eps = new uint8[](4);
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = training; cfg.epsPct = training ? 50 : 0; cfg.raceEps = eps;
            cfg.maxTicks = 100; cfg.seed = sd * 7919; cfg.contentionMode = 1;
            cfg.duelGame = 1; cfg.alphaPpm = 100_000;
            uint256 g0 = gasleft();
            engine.runRace(OP, ids, id, cfg);
            uint256 used = g0 - gasleft();
            if (used > maxGas) maxGas = used;
        }
    }

    function _pro() internal pure returns (bytes memory) {
        return hex"11111111111111111111111110101010101010101411111011101111111011101111101110111010101112111110111011301111111011111010101110111210101111101110111011101110111118111011101110111011111811101110111011101111181810101010101010111111111111111111111111";
    }
    function _legend() internal pure returns (bytes memory) {
        return hex"11111111111111111111111111111010101010111010101014111110111011101110111111121111101210111012101110101011111011111111111111101110111110101010101010101011101111101111111111111110111011111010101010101010101110111111101110111011111111101111181210111011101010111011111811111110111111101110111118183010101010301010101111111111111111111111111111";
    }
}
