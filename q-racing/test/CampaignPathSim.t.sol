// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// CAMPAIGN PATH SIM — research harness (sims profile), the REAL product path
// through the probe-gated curriculum (owner rulings 2026-09-30,
// research/campaign-trials.md §3-§6):
//
//   founder (script/data/genesis-stars.json, kind 2)
//     -> starter pet (Genesis.mintStarter's op: a bud of the founder)
//     -> WorldCampaign.budFromPet(W1)  -> the documented PLAYER PROTOCOL:
//          for each rung in order: train(16) then probe(); repeat until the
//          probe graduates the rung; a rung that eats CAP races -> rebirth
//          (budFromPet into the same slot) up to LIVES lives;
//          all rungs graduated -> trial() up to 5 attempts.
//     -> WorldCampaign.budFromBud(W2 <- the W1-certified bud) -> same protocol
//     -> WorldCampaign.budFromBud(W3 / W4 <- the certified W1 / W2 bud): the
//        PROMOTED kind-3 bud, head-only training (the world's nnTrainMask).
//
// Every call is the deployed contract's; nothing is engine-direct. The W1/W2
// part is reproduced SEED FOR SEED by the offline engine twin (scratch
// chain.py) — the log lines are diffed, which validates the on-chain gate
// implementation and lets the twin carry the 60-seed statistics.
//
// Output:
//   PROBE|w|line|seed|life|rung|races|passed|graduated|n|gas
//   RETAIN|w|line|seed|life|prior|passed|recorded|n|gas   (lineage retention, 2026-10-02)
//   LIFE|w|line|seed|life|ok|races
//   KEEP|w|line|seed|prior|passes|of   (after certification: `of` more retain()
//        calls on fresh seeds — the independent "still drives the earlier world")
//   TRIAL|w|line|seed|attempt|meanX10|certified|gas
//   DONE|w|line|seed|certified|lives|races
//
// Env: PS_LINE (0 ladder 1 ring 2 balanced) or PS_LINES (bitmask), PS_SEED0, PS_NSEED, PS_WORLDS
// (bitmask 1=W1 2=W2 4=W3 8=W4 16=W5 32=W6 — W5 / W6 branch in from the W1 bud,
// 2026-10-03), PS_LIVES (8), PS_CAP (800), PS_W3SRC (1 = W1 bud, 2 = W2 bud),
// PS_ROOT (0 starter, 1 same-line NN foal, 2 cross-line NN foal with dam line
// PS_LINEB; research/nn-breeding.md §0.5).

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {CampaignLib} from "../src/CampaignLib.sol";
import {WorldBuilder} from "../script/WorldBuilder.sol";
import {ContentBuilder} from "../script/ContentBuilder.sol";

contract CampaignPathSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    PetNFT petNFT;
    WorldCampaign wc;
    MockUSDC usdc;
    WorldBuilder.BuildResult r;
    uint32 world6Id;
    string json;
    uint32 cap;
    uint32 lives;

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
        cap = uint32(vm.envOr("PS_CAP", uint256(800)));
        lives = uint32(vm.envOr("PS_LIVES", uint256(8)));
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

    function player(uint256 line, uint256 s) public pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked("PathSim.player", line, s)))));
    }

    function walkSeed(uint32 w, uint256 line, uint256 s, uint256 life) public pure returns (uint32) {
        return uint32(uint256(keccak256(abi.encodePacked("PathSim.walk", w, line, s, life))));
    }

    /// The Genesis starter pet of (line, s), owned by the run's player.
    /// PS_ROOT (research/nn-breeding.md §0.5): 0 = the starter (default);
    /// 1 = an NN FOAL of two starters of `line` (seeds s and s + 10000);
    /// 2 = a CROSS-line foal, stud `line` x dam PS_LINEB (default line + 1).
    /// The foal op is Breeding.breed's: setBrainKind(foal, kind, seed) +
    /// breedBrains(stud, dam, foal, seed, 15, 40), seed keccak("NNB.breed",
    /// lineA, lineB, s) — the twin's (scratch af/breed_study.js).
    function _starter(uint256 line, uint256 s, address p) internal returns (uint256 petId) {
        petId = _genesisPet(line, s, p);
        uint256 root = vm.envOr("PS_ROOT", uint256(0));
        if (root != 0) {
            uint256 lineB = root == 1 ? line : vm.envOr("PS_LINEB", (line + 1) % 3);
            uint256 dam = _genesisPet(lineB, s + 10000, p);
            uint256 foal = petNFT.mint(p);
            uint32 bseed = uint32(uint256(keccak256(abi.encodePacked("NNB.breed", line, lineB, s))));
            engine.setBrainKind(foal, engine.brainKind(petId), bseed);
            engine.breedBrains(petId, dam, foal, bseed, 15, 40);
            petId = foal;
        }
        usdc.mint(p, 1_000e6);
        vm.prank(p);
        usdc.approve(address(wc), type(uint256).max);
    }

    function _genesisPet(uint256 line, uint256 s, address p) internal returns (uint256 petId) {
        petId = petNFT.mint(p);
        CampaignLib.bud(engine, _founder(line), petId, uint32(uint256(keccak256(abi.encodePacked("PathSim.genesis", line, s)))));
    }

    struct Run {
        uint32 w;
        uint256 line;
        uint256 s;
        address p;
        uint256 life;
        uint32 total;
    }

    /// The documented player protocol on one world, slot 0. Returns true once
    /// every rung graduated (the bud is then ready for the Trial).
    function _curriculum(Run memory u) internal returns (bool) {
        (uint256[] memory rungs,,,,,,) = wc.worldInfo(u.w);
        for (uint256 rung; rung < rungs.length; rung++) {
            (uint64 grad,,) = wc.rungState(u.p, u.w, 0);
            if ((grad >> rung) & 1 == 1) continue;
            uint32 spent;
            while (true) {
                vm.prank(u.p);
                wc.train(u.w, 0, rung, 16);
                spent += 16;
                u.total += 16;
                uint256 g0 = gasleft();
                vm.prank(u.p);
                (bool ok, bool gr, uint16[] memory st,) = wc.probe(u.w, 0, rung);
                uint256 used = g0 - gasleft();
                (,, uint32 races,,) = wc.budInfo(u.p, u.w, 0);
                console2.log(
                    string.concat(
                        "PROBE|", vm.toString(u.w), "|", vm.toString(u.line), "|", vm.toString(u.s), "|", vm.toString(u.life),
                        "|", vm.toString(rung), "|", vm.toString(races), "|", ok ? "1" : "0", "|", gr ? "1" : "0", "|",
                        string.concat(vm.toString(st.length), "|", vm.toString(used))
                    )
                );
                if (gr) break;
                if (spent >= cap) return false;
            }
        }
        return true;
    }

    /// Lives loop (rebirth = bud again into slot 0) then up to 5 Trials.
    function _world(Run memory u, bool fromPet, uint256 petId, uint32 srcWorld) internal returns (bool cert) {
        bool ok;
        uint256 maxLives = u.w > 2 ? vm.envOr("PS_LIVES_VERB", uint256(lives)) : lives;
        for (u.life = 0; u.life < maxLives; u.life++) {
            uint32 seed = walkSeed(u.w, u.line, u.s, u.life);
            vm.prank(u.p);
            if (fromPet) wc.budFromPet(u.w, 0, petId, seed);
            else wc.budFromBud(u.w, 0, srcWorld, 0, seed);
            ok = _curriculum(u);
            if (ok) ok = _retainAll(u);
            (,, uint32 races,,) = wc.budInfo(u.p, u.w, 0);
            console2.log(
                string.concat(
                    "LIFE|", vm.toString(u.w), "|", vm.toString(u.line), "|", vm.toString(u.s), "|", vm.toString(u.life),
                    "|", ok ? "1" : "0", "|", vm.toString(races)
                )
            );
            if (ok) break;
        }
        if (ok) {
            for (uint256 a = 1; a <= 5 && !cert; a++) {
                uint256 g0 = gasleft();
                vm.prank(u.p);
                (uint32 mean, bool c) = wc.trial(u.w, 0);
                uint256 used = g0 - gasleft();
                cert = c;
                console2.log(
                    string.concat(
                        "TRIAL|", vm.toString(u.w), "|", vm.toString(u.line), "|", vm.toString(u.s), "|", vm.toString(a),
                        "|", vm.toString(mean), "|", c ? "1" : "0", "|", vm.toString(used)
                    )
                );
            }
        }
        if (cert) _keep(u);
        console2.log(
            string.concat(
                "DONE|", vm.toString(u.w), "|", vm.toString(u.line), "|", vm.toString(u.s), "|", cert ? "1" : "0", "|",
                vm.toString(u.life + 1), "|", vm.toString(u.total)
            )
        );
    }

    /// Every lineage world: retain() up to 5 attempts (the documented player);
    /// a world that is not recorded ends the life (rebirth).
    function _retainAll(Run memory u) internal returns (bool) {
        (uint64 lin,,, uint8 rr,,,) = wc.lineageOf(u.p, u.w, 0);
        if (rr == 0) return true;
        for (uint32 pw; pw < 64; pw++) {
            if ((lin >> pw) & 1 == 0) continue;
            bool rec;
            for (uint256 a; a < 5 && !rec; a++) {
                uint256 g0 = gasleft();
                vm.prank(u.p);
                (bool ok, bool rc, uint16[] memory st,) = wc.retain(u.w, 0, pw);
                rec = rc;
                console2.log(
                    string.concat(
                        "RETAIN|", vm.toString(u.w), "|", vm.toString(u.line), "|", vm.toString(u.s), "|", vm.toString(u.life),
                        "|", vm.toString(pw), "|", ok ? "1" : "0", "|", rc ? "1" : "0", "|",
                        string.concat(vm.toString(st.length), "|", vm.toString(g0 - gasleft()))
                    )
                );
            }
            if (!rec) return false;
        }
        return true;
    }

    /// After certification: PS_KEEP (3) more retain() calls per lineage world
    /// on fresh seeds (eval only; a certified bud's call is never recorded).
    function _keep(Run memory u) internal {
        (uint64 lin,,, uint8 rr,,,) = wc.lineageOf(u.p, u.w, 0);
        if (rr == 0) return;
        uint256 k = vm.envOr("PS_KEEP", uint256(3));
        for (uint32 pw; pw < 64; pw++) {
            if ((lin >> pw) & 1 == 0) continue;
            uint256 pass;
            for (uint256 a; a < k; a++) {
                vm.prank(u.p);
                (bool ok,,,) = wc.retain(u.w, 0, pw);
                if (ok) pass++;
            }
            console2.log(
                string.concat(
                    "KEEP|", vm.toString(u.w), "|", vm.toString(u.line), "|", vm.toString(u.s), "|", vm.toString(pw), "|",
                    vm.toString(pass), "|", vm.toString(k)
                )
            );
        }
    }

    function _path(uint256 line, uint256 s) internal {
        uint256 worlds = vm.envOr("PS_WORLDS", uint256(3));
        address p = player(line, s);
        uint256 petId = _starter(line, s, p);
        bool c1;
        bool c2;
        if (worlds & 1 != 0) c1 = _world(Run(r.world1Id, line, s, p, 0, 0), true, petId, 0);
        if (worlds & 2 != 0 && c1) c2 = _world(Run(r.world2Id, line, s, p, 0, 0), false, 0, r.world1Id);
        uint256 src = vm.envOr("PS_W3SRC", uint256(1));
        uint32 srcW = src == 2 ? r.world2Id : r.world1Id;
        bool srcOk = src == 2 ? c2 : c1;
        if (worlds & 4 != 0 && srcOk) _world(Run(r.world3Id, line, s, p, 0, 0), false, 0, srcW);
        if (worlds & 8 != 0 && srcOk) _world(Run(r.world4Id, line, s, p, 0, 0), false, 0, srcW);
        if (worlds & 16 != 0 && c1) _world(Run(r.world5Id, line, s, p, 0, 0), false, 0, r.world1Id);
        if (worlds & 32 != 0 && c1) _world(Run(world6Id, line, s, p, 0, 0), false, 0, r.world1Id);
    }

    function test_path() public {
        uint256 s0 = vm.envOr("PS_SEED0", uint256(0));
        uint256 n = vm.envOr("PS_NSEED", uint256(1));
        uint256 lines = vm.envOr("PS_LINES", uint256(1) << vm.envOr("PS_LINE", uint256(0)));
        for (uint256 line; line < 3; line++) {
            if ((lines >> line) & 1 == 0) continue;
            for (uint256 s = s0; s < s0 + n; s++) _path(line, s);
        }
    }
}
