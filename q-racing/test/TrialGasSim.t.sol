// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// TRIAL GAS SIM — research harness (sims profile). Per-race gas of the
// campaign's eval / training races as a function of the tick budget, kind 2 vs
// kind 3, on the shipped world content (lane w4-trial-gas, research/campaign-
// trials.md §26). Engine-direct races on the deployed WorldBuilder content:
//   PROF|world|kind|mode|maxTicks|ticks|fin|gas
// mode: E = eval (eps 4, the Trial's nerves), G = greedy (probe nerves),
//       T = training (the world's train cfg; kind 3 under the world's mask).

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {CampaignLib} from "../src/CampaignLib.sol";
import {WorldRegistry} from "../src/WorldRegistry.sol";
import {WorldBuilder} from "../script/WorldBuilder.sol";
import {ContentBuilder} from "../script/ContentBuilder.sol";

contract TrialGasSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    PetNFT petNFT;
    WorldCampaign wc;
    MockUSDC usdc;
    WorldBuilder.BuildResult r;
    uint32 world6Id;
    string json;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        petNFT = new PetNFT(address(this));
        usdc = new MockUSDC();
        wc = new WorldCampaign(engine, IPetNFTView(address(petNFT)), IERC20(address(usdc)), address(0xD15));
        engine.setCaller(address(this), true);
        engine.setCaller(address(wc), true);
        r = WorldBuilder.build(tm, wc);
        world6Id = ContentBuilder.buildFarm(tm, wc, r.world1Id).worldId;
        json = vm.readFile("script/data/genesis-stars.json");
    }

    function _founder(uint256 line) internal returns (uint256 carId) {
        string[3] memory names = ["ladder", "ring", "balanced"];
        carId = 0x57A00001 + line;
        if (engine.brainKind(carId) != 0) return carId;
        string[] memory raw = vm.parseJsonStringArray(json, string.concat(".", names[line], ".words"));
        uint256[] memory words = new uint256[](raw.length);
        for (uint256 i; i < raw.length; i++) words[i] = vm.parseUint(raw[i]);
        engine.setBrainKind(carId, 2, 1);
        engine.setNNBrainWeights(carId, words);
    }

    function _race(uint32 w, uint256 car, uint256 trk, uint16 maxTicks, uint8 mode, uint8 kind)
        internal
        returns (uint256 used, bool fin, uint16 steps)
    {
        WorldRegistry.ModeSpec memory m = wc.worldMode(w);
        QRaceEngine.RaceCfg memory cfg;
        if (mode == 2) {
            cfg = CampaignLib.trainCfg(0, 77, kind, m);
            if (kind >= 3) {
                (,,,,, uint16 mask) = wc.gateInfo(w);
                cfg.nnTrainMask = mask;
            }
        } else {
            cfg = CampaignLib.trialCfg(maxTicks, kind, 1234, m);
            cfg.raceEps[0] = mode == 0 ? 4 : 0;
        }
        uint256[] memory ids = new uint256[](1);
        ids[0] = car;
        uint256 g0 = gasleft();
        (, fin, steps) = engine.runRace(address(this), ids, trk, cfg);
        used = g0 - gasleft();
    }

    function _log(uint32 w, uint8 kind, uint8 mode, uint16 mt, bool fin, uint16 st, uint256 used) internal pure {
        string[3] memory modes = ["E", "G", "T"];
        console2.log(
            string.concat(
                "PROF|", vm.toString(w), "|", vm.toString(kind), "|", modes[mode], "|", vm.toString(mt), "|",
                vm.toString(st), "|", fin ? "1" : "0", "|", vm.toString(used)
            )
        );
    }

    /// One kind-2 race on W5's first Trial draw (44 ticks) — the flamegraph
    /// target (forge test --flamegraph --match-test test_flame_k2).
    function test_flame_k2() public {
        uint256 a = _founder(0);
        uint256 trk = wc.trialPoolOf(r.world5Id)[0] >> 16;
        _race(r.world5Id, a, trk, 44, 0, 2);
    }

    /// Fixed per-race costs: a cold track read, a cold brain read, a 1-tick race
    /// (cold track) and a 1-tick race on a warm track, per world, kind 2 and 3.
    function test_fixed() public {
        uint256 a = _founder(0);
        uint256 k3 = 0xBEEF03;
        engine.setBrainKind(k3, 2, 5);
        engine.breedBrains(a, a, k3, 5, 0, 100);
        engine.promoteHeads(k3, k3, 3, 5);
        uint32[6] memory ws = [r.world1Id, r.world2Id, r.world3Id, r.world4Id, r.world5Id, world6Id];
        for (uint256 wi; wi < 6; wi++) {
            uint256[] memory pool = wc.trialPoolOf(ws[wi]);
            for (uint8 kind = 2; kind <= 3; kind++) {
                uint256 car = kind == 2 ? a : k3;
                uint256 trk = pool[kind] >> 16; // a draw no earlier race of this test touched
                uint256 g0 = gasleft();
                tm.getTrack(trk);
                uint256 gTrack = g0 - gasleft();
                g0 = gasleft();
                engine.getNNBrain(car);
                uint256 gBrain = g0 - gasleft();
                (uint256 u1,,) = _race(ws[wi], car, pool[kind + 4] >> 16, 1, 0, kind);
                (uint256 u2,,) = _race(ws[wi], car, pool[kind + 4] >> 16, 1, 0, kind);
                console2.log(
                    string.concat(
                        "FIXED|", vm.toString(ws[wi]), "|", vm.toString(kind), "|track ", vm.toString(gTrack), "|brain ",
                        vm.toString(gBrain), "|race1 cold ", vm.toString(u1), "|race1 warm ", vm.toString(u2)
                    )
                );
            }
        }
    }

    /// Per-race gas vs the tick budget for a raw founder (kind 2) and the same
    /// brain promoted to kind 3, on the first Trial-pool draw of each world.
    function test_profile() public {
        uint256 a = _founder(0);
        uint256 k3 = 0xBEEF03;
        engine.setBrainKind(k3, 2, 5);
        engine.breedBrains(a, a, k3, 5, 0, 100);
        engine.promoteHeads(k3, k3, 3, 5);
        uint32[6] memory ws = [r.world1Id, r.world2Id, r.world3Id, r.world4Id, r.world5Id, world6Id];
        uint16[5] memory mts = [uint16(1), 2, 10, 20, 40];
        for (uint256 wi; wi < 6; wi++) {
            uint32 w = ws[wi];
            uint256 e = wc.trialPoolOf(w)[0];
            uint256 trk = e >> 16;
            for (uint8 kind = 2; kind <= 3; kind++) {
                uint256 car = kind == 2 ? a : k3;
                for (uint256 i; i < 5; i++) {
                    (uint256 used, bool fin, uint16 st) = _race(w, car, trk, mts[i], 0, kind);
                    _log(w, kind, 0, mts[i], fin, st, used);
                }
                (uint256 u2, bool f2, uint16 s2) = _race(w, car, trk, 40, 1, kind);
                _log(w, kind, 1, 40, f2, s2, u2);
                (uint256 u3, bool f3, uint16 s3) = _race(w, car, trk, 0, 2, kind);
                _log(w, kind, 2, 0, f3, s3, u3);
            }
        }
    }
}
