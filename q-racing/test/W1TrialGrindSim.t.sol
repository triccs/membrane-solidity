// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// W1 TRIAL GRIND SIM — research harness, not a regression test.
//
// Owner ruling 2026-09-28 #2: "luck-proof W1's 650 bar". The ghost pass-rule
// sim (test/GhostPassRuleSim.t.sol, research/inverted-ghost.md §10) found 2 of
// 5 single-rung TABULAR memorizer seeds pass the W1 Trial bar solo. This
// harness re-runs the finding-#32 GRIND protocol on the W1 world EXACTLY AS
// REGISTERED (script/WorldBuilder.build: the 11-rung curriculum incl. the two
// venturi M4 rungs; the Trial through the exact WorldCampaign trial cfg =
// CampaignLib.trialCfg(maxTicks 0 -> engine default 100), 8 races at eps 4,
// seeds base + r*977, DNF 100) and measures CANDIDATE TRIAL GEOMETRIES side by
// side: every arm is raised ONCE per seed and then grinds every candidate
// (training is shared, so a candidate costs only its grind).
//
// ARMS (the bud; engine-direct raising with the live CampaignLib.trainCfg):
//   BLIND      untrained
//   MEM_*      trained ONLY on one W1 rung (the adversary picks the rung):
//              3J, pool[0] 6J, pool[1] 7J, pool[2] 8J, venturiA, ROOKIE
//   INTENDED   the registered curriculum: ROOKIE 360 / 1J 360 / 3J 1200 gated,
//              then the 8 later rungs (6 ladders + 2 venturi) round-robin in
//              40-race blocks until all 8 finish (<= 4800), <= 2 imprints
//   GENESIS    (test_genesis) buds (mutate 15, inherit 100 — CampaignLib.bud,
//              the WorldCampaign budding op) of the three founder lines in
//              script/data/genesis-stars.json: the product path a Genesis
//              starter takes into W1, frozen.
// Kinds: TABULAR (createPet pets) and NN kind 2 (the Genesis lines' kind).
//
// CANDIDATE TRIALS (all never-trained; ladder segments use the registered
// trial's salt 0x21 strides/fast sides):
//   T0 the pre-2026-09-28 W1 trial: the 7J ladder 0x21
//   T6 WorldBuilder.buildLeadLadder(7, 0x21, 4): T0 behind a 4-cell west->east
//      lead-in corridor (start with goo behind it) — the NEW W1 trial
//   T7 the same with a 7-cell lead-in
//   (first round, rejected — INTENDED 97-100% DNF: T1/T3/T5 horizontal jogs
//   between segments, T2 goo junction rows; research/inverted-ghost.md §11)
// Rationale (research/inverted-ghost.md §11): the W1 trial uses 12 tabular
// states and ANY single >= 3J ladder rung covers all 12 — memorization
// transfers by construction. The corridor states (walls above/below, road
// left/right -> RIGHT; goo behind the start) are taught consistently by the
// ROOKIE/venturi rungs and occur in no ladder.
//
// Run (sims profile; each test is one kind x seed, ~minutes):
//   FOUNDRY_PROFILE=sims forge test --match-path test/W1TrialGrindSim.t.sol --match-test test_tab_seed0 -vv
// Env: W1_ATT (attempts per arm per candidate, default 40), W1_MEM (memorizer
// races, default 4800 tabular / 2400 NN).
// Output: "G|<kind>|<arm>|<seed>|<cand>|<hex>" one score byte per race (steps,
// or 100 = DNF), attempts in order; "OPT|<cand>|<ticks>" per candidate.

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {WorldRegistry} from "../src/WorldRegistry.sol";
import {CampaignLib} from "../src/CampaignLib.sol";
import {WorldBuilder} from "../script/WorldBuilder.sol";

contract W1TrialGrindSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    WorldCampaign wc;
    WorldBuilder.BuildResult r;
    WorldBuilder.Legacy L;
    uint256[] cands;
    string[] candName;
    uint32 att;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        PetNFT petNFT = new PetNFT(address(this));
        MockCDT usdc = new MockCDT();
        wc = new WorldCampaign(engine, IPetNFTView(address(petNFT)), IERC20(address(usdc)), address(0xD15));
        engine.setCaller(address(this), true);
        engine.setCaller(address(wc), true);
        r = WorldBuilder.build(tm, wc);
        L = WorldBuilder.legacyW1(tm);
        att = uint32(vm.envOr("W1_ATT", uint256(40)));
        _cand(WorldBuilder._buildLadder(tm, 7, 0x21), "T0"); // the pre-2026-09-28 W1 trial
        // Rejected by the first on-chain grind (tabular, 4 seeds x 40; INTENDED
        // 97-100% DNF — the jog junctions are states ladder-raised brains
        // resolve inconsistently): T1 jogs 1,3,5; T2 goo junctions; T3 5J jog
        // every segment; T5 jogs 2,4 (a since-removed buildJogLadder). Screened
        // offline (Q-table emulator over test_dump*) and measured here:
        _cand(WorldBuilder.buildLeadLadder(tm, 7, 0x21, 4), "T6");
        _cand(WorldBuilder.buildLeadLadder(tm, 7, 0x21, 7), "T7");
    }

    function _cand(uint256 id, string memory name) internal {
        cands.push(id);
        candName.push(name);
    }

    // ------------------------------------------------------------ training
    function trainOn(uint256 car, uint256 trk, uint32 walk, uint32 from, uint32 n) external {
        uint256[] memory ids = new uint256[](1);
        ids[0] = car;
        WorldRegistry.ModeSpec memory m;
        uint8 kind = engine.brainKind(car);
        for (uint32 i; i < n; i++) {
            engine.runRace(address(this), ids, trk, CampaignLib.trainCfg(from + i, walk, kind, m));
        }
    }

    function soloMean(uint256 car, uint256 trk, uint32 base) public returns (uint32 mx10) {
        uint256[] memory ids = new uint256[](1);
        ids[0] = car;
        WorldRegistry.ModeSpec memory m;
        uint8 kind = engine.brainKind(car);
        uint32 total;
        for (uint32 i; i < 8; i++) {
            (, bool fin, uint16 steps) =
                engine.runRace(address(this), ids, trk, CampaignLib.trialCfg(0, kind, base + i * 977, m));
            total += fin ? steps : 100;
        }
        mx10 = total * 10 / 8;
    }

    function allFinish(uint256 car, uint256 trk) public returns (bool) {
        return this.soloMean(car, trk, 70_000) < 1000;
    }

    function trainUntil(uint256 car, uint256 trk, uint32 walk, uint32 r0, uint32 cap) public returns (uint32 rr) {
        rr = r0;
        uint32 end = r0 + cap;
        while (rr < end) {
            this.trainOn(car, trk, walk, rr, 40);
            rr += 40;
            if (allFinish(car, trk)) break;
        }
    }

    function _later(uint256 i) internal view returns (uint256) {
        if (i < 6) return L.pool[i];
        return i == 6 ? L.venturiA : L.venturiB;
    }

    function _allLater(uint256 car) internal returns (bool) {
        for (uint256 i; i < 8; i++) if (!allFinish(car, _later(i))) return false;
        return true;
    }

    /// The registered W1 curriculum (see header). Returns the gate result.
    function raiseIntended(uint256 car, uint8 kind, uint32 base) public returns (bool ok, uint32 rr) {
        for (uint8 im; im < 2 && !ok; im++) {
            engine.setBrainKind(car, kind, base + im);
            uint32 walk = base + uint32(im) * 1_000_003;
            rr = 0;
            rr = trainUntil(car, L.rookie, walk, rr, 360);
            rr = trainUntil(car, L.t1j, walk, rr, 360);
            rr = trainUntil(car, L.t3j, walk, rr, 1200);
            uint32 end = rr + 4800;
            while (rr < end) {
                this.trainOn(car, _later((rr / 40) % 8), walk, rr, 40);
                rr += 40;
                if ((rr / 40) % 8 == 0 && _allLater(car)) {
                    ok = true;
                    break;
                }
            }
        }
    }

    function raiseOn(uint256 car, uint8 kind, uint256 trk, uint32 walk, uint32 n) public {
        engine.setBrainKind(car, kind, walk);
        for (uint32 i; i < n; i += 40) this.trainOn(car, trk, walk, i, 40);
    }

    // ------------------------------------------------------------ grind
    /// `att` solo Trials of `car` on `trk`: one score byte per race.
    function grind(uint256 car, uint256 trk, uint32 salt) public returns (bytes memory out) {
        out = new bytes(att * 8);
        for (uint32 a; a < att; a++) {
            bytes memory o = this.attempt(car, trk, uint32(uint256(keccak256(abi.encodePacked("W1G", salt, a)))));
            for (uint256 i; i < 8; i++) out[a * 8 + i] = o[i];
        }
    }

    function attempt(uint256 car, uint256 trk, uint32 base) external returns (bytes memory o) {
        o = new bytes(8);
        uint256[] memory ids = new uint256[](1);
        ids[0] = car;
        WorldRegistry.ModeSpec memory m;
        uint8 kind = engine.brainKind(car);
        for (uint32 i; i < 8; i++) {
            uint32 seed;
            unchecked {
                seed = base + i * 977;
            }
            (, bool fin, uint16 steps) = engine.runRace(address(this), ids, trk, CampaignLib.trialCfg(0, kind, seed, m));
            o[i] = bytes1(uint8(fin ? steps : 100));
        }
    }

    function _grindAll(string memory tag, string memory arm, uint256 s, uint256 car, uint32 salt) internal {
        for (uint256 c; c < cands.length; c++) {
            bytes memory out = grind(car, cands[c], salt * 16 + uint32(c));
            console2.log(string.concat("G|", tag, "|", arm, "|", vm.toString(s), "|", candName[c], "|", vm.toString(out)));
        }
    }

    // ------------------------------------------------------------ arms
    function _memTrack(uint256 i) internal view returns (uint256, string memory) {
        if (i == 0) return (L.t3j, "MEM_3J");
        if (i == 1) return (L.pool[0], "MEM_P6J");
        if (i == 2) return (L.pool[1], "MEM_P7J");
        if (i == 3) return (L.pool[2], "MEM_P8J");
        if (i == 4) return (L.venturiA, "MEM_VA");
        return (L.rookie, "MEM_ROOK");
    }

    function _runSeed(uint8 kind, uint256 s) internal {
        string memory tag = kind == 0 ? "TAB" : "NN2";
        uint32 memRaces = uint32(vm.envOr("W1_MEM", uint256(kind == 0 ? 4800 : 2400)));
        uint32 k = uint32(kind) * 0x1000_000 + uint32(s) * 7919;
        _logOpt();
        // BLIND
        uint256 car = uint256(keccak256(abi.encodePacked("W1.bud", kind, uint256(0), s)));
        engine.setBrainKind(car, kind, k);
        _grindAll(tag, "BLIND", s, car, k + 1);
        // INTENDED
        car = uint256(keccak256(abi.encodePacked("W1.bud", kind, uint256(1), s)));
        (bool ok, uint32 rr) = raiseIntended(car, kind, 0x5100_0000 + k);
        console2.log(string.concat("INTENDED|", tag, "|", vm.toString(s), "|ok|", ok ? "1" : "0", "|races|", vm.toString(rr)));
        _grindAll(tag, "INTENDED", s, car, k + 2);
        // MEMORIZERS
        uint256 nMem = kind == 0 ? 6 : 2;
        for (uint256 i; i < nMem; i++) {
            (uint256 trk, string memory name) = _memTrack(kind == 0 ? i : (i == 0 ? 3 : 0));
            car = uint256(keccak256(abi.encodePacked("W1.bud", kind, uint256(2 + i), s)));
            raiseOn(car, kind, trk, 0x5200_0000 + k + uint32(i) * 131, memRaces);
            _grindAll(tag, name, s, car, k + 3 + uint32(i));
        }
    }

    function _logOpt() internal {
        for (uint256 c; c < cands.length; c++) {
            (uint8 w, uint8 h, uint16 par, bytes memory tiles,, bytes memory starts) = tm.getTrack(cands[c]);
            console2.log(
                string.concat(
                    "OPT|", candName[c], "|", vm.toString(CampaignLib.optimalTicks(w, h, tiles, starts)), "|par|",
                    vm.toString(par), "|dims|", vm.toString(w), "x", vm.toString(h)
                )
            );
        }
    }

    function test_opt() public {
        _logOpt();
    }

    function test_tab_seed0() public { _runSeed(0, 0); }
    function test_tab_seed1() public { _runSeed(0, 1); }
    function test_tab_seed2() public { _runSeed(0, 2); }
    function test_tab_seed3() public { _runSeed(0, 3); }
    function test_tab_seed4() public { _runSeed(0, 4); }
    function test_tab_seed5() public { _runSeed(0, 5); }
    function test_tab_seed6() public { _runSeed(0, 6); }
    function test_tab_seed7() public { _runSeed(0, 7); }

    function test_nn_seed0() public { _runSeed(2, 0); }
    function test_nn_seed1() public { _runSeed(2, 1); }
    function test_nn_seed2() public { _runSeed(2, 2); }
    function test_nn_seed3() public { _runSeed(2, 3); }
    function test_nn_seed4() public { _runSeed(2, 4); }

    // ------------------------------------------------------------ Q dumps
    /// Offline design aid (research/inverted-ghost.md §11): dump every SEEN
    /// tabular Q row (the policy over the 6^4 solo state keys) of each arm so
    /// candidate trial geometries can be screened by greedy/eps simulation
    /// before an on-chain grind. Line: "Q|<arm>|<seed>|<hex key:word,...>".
    function _dump(string memory arm, uint256 s, uint256 car) internal view {
        uint8[6] memory fl = [0, 1, 2, 3, 4, 6];
        string memory line = string.concat("Q|", arm, "|", vm.toString(s), "|");
        for (uint256 k; k < 1296; k++) {
            uint32 key = uint32(fl[k % 6]) | (uint32(fl[(k / 6) % 6]) << 4) | (uint32(fl[(k / 36) % 6]) << 8)
                | (uint32(fl[k / 216]) << 12);
            uint256 w = engine.brainStore().qWord(car, key);
            if (w & (1 << 32) != 0) line = string.concat(line, vm.toString(key), ":", vm.toString(w & 0xFFFFFFFF), ",");
        }
        console2.log(line);
    }

    function _dumpSeed(uint256 s) internal {
        uint32 k = uint32(s) * 7919 + 0x0D00_0000;
        uint256 car = uint256(keccak256(abi.encodePacked("W1.dump", uint256(1), s)));
        (bool ok, uint32 rr) = raiseIntended(car, 0, 0x5100_0000 + k);
        console2.log(string.concat("INTENDED|dump|", vm.toString(s), "|ok|", ok ? "1" : "0", "|races|", vm.toString(rr)));
        _dump("INTENDED", s, car);
        uint32 memRaces = uint32(vm.envOr("W1_MEM", uint256(4800)));
        for (uint256 i; i < 6; i++) {
            (uint256 trk, string memory name) = _memTrack(i);
            car = uint256(keccak256(abi.encodePacked("W1.dump", uint256(2 + i), s)));
            raiseOn(car, 0, trk, 0x5200_0000 + k + uint32(i) * 131, memRaces);
            _dump(name, s, car);
        }
        car = uint256(keccak256(abi.encodePacked("W1.dump", uint256(9), s)));
        raiseOn(car, 0, L.t1j, 0x5300_0000 + k, memRaces);
        _dump("MEM_1J", s, car);
    }

    function test_dump0() public { _dumpSeed(0); }
    function test_dump1() public { _dumpSeed(1); }
    function test_dump2() public { _dumpSeed(2); }
    function test_dump3() public { _dumpSeed(3); }
    function test_dump4() public { _dumpSeed(4); }
    function test_dump5() public { _dumpSeed(5); }
    function test_dump6() public { _dumpSeed(6); }
    function test_dump7() public { _dumpSeed(7); }

    // ------------------------------------------------------------ W2 spot-check
    /// Does W2 "Venturi" (bar 600) have the same single-rung memorizer hole?
    /// A tabular brain trained ONLY on one W2 rung (venturi 0x0A or 0x2D,
    /// 4800 races) grinds the registered W2 trial (venturi 0x0C) 40x.
    function _w2Seed(uint256 s) internal {
        uint256[2] memory trk = [L.venturiA, L.venturi2D];
        string[2] memory nm = ["W2MEM_VA", "W2MEM_V2D"];
        for (uint256 i; i < 2; i++) {
            uint256 car = uint256(keccak256(abi.encodePacked("W2.mem", i, s)));
            raiseOn(car, 0, trk[i], 0x5400_0000 + uint32(s) * 7919 + uint32(i) * 131, 4800);
            bytes memory out = grind(car, L.trial2, uint32(0x7700 + s * 16 + i));
            console2.log(string.concat("G|TAB|", nm[i], "|", vm.toString(s), "|W2T|", vm.toString(out)));
        }
    }

    function test_w2_seed0() public { _w2Seed(0); }
    function test_w2_seed1() public { _w2Seed(1); }
    function test_w2_seed2() public { _w2Seed(2); }
    function test_w2_seed3() public { _w2Seed(3); }
    function test_w2_seed4() public { _w2Seed(4); }

    // ------------------------------------------------------------ genesis
    function _founder(string memory json, string memory name, uint256 carId) internal returns (bool) {
        string memory root = string.concat(".", name);
        if (!vm.keyExistsJson(json, root)) return false;
        uint8 kind = uint8(vm.parseJsonUint(json, string.concat(root, ".kind")));
        string[] memory raw = vm.parseJsonStringArray(json, string.concat(root, ".words"));
        uint256[] memory words = new uint256[](raw.length);
        for (uint256 i; i < raw.length; i++) words[i] = vm.parseUint(raw[i]);
        engine.setBrainKind(carId, kind, 1);
        engine.setNNBrainWeights(carId, words);
        return true;
    }

    /// The three founder lines, each budded 5x (CampaignLib.bud: mutate 15,
    /// inherit 100 — the WorldCampaign budFromPet op) and ground frozen.
    function test_genesis() public {
        _logOpt();
        string memory json = vm.readFile("script/data/genesis-stars.json");
        string[3] memory names = ["ladder", "ring", "balanced"];
        for (uint256 l; l < 3; l++) {
            uint256 src = 0x6E6E0000 + l;
            if (!_founder(json, names[l], src)) continue;
            for (uint256 b; b < 5; b++) {
                uint256 bud = uint256(keccak256(abi.encodePacked("W1.gen", l, b)));
                CampaignLib.bud(engine, src, bud, uint32(9_001 + b * 991));
                _grindAll("GEN", names[l], b, bud, uint32(0x6E00 + l * 16 + b));
            }
        }
    }
}
