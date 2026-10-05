// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// IG-ENTRY GATE PATH SIM — research harness (sims profile), research/
// inverted-ghost.md §12 (owner ruling 2026-10-03 B). The REAL product path
// through a probe-gated IG ENTRY built from FAMILY rungs:
//
//   founder (script/data/genesis-stars.json, kind 2)
//     -> Genesis starter pet (a bud of the founder; the CampaignPathSim op)
//     -> CommunityCampaign.budFromPet(entry 2) -> the documented PLAYER PROTOCOL:
//          per rung in order: train(16) then probe(); until the probe graduates
//          the rung; a rung that eats CAP races -> rebirth (budFromPet into the
//          same slot, next life's walk seed), <= LIVES lives;
//     -> every rung graduated -> the IG TIME_BAR ghost trial (commit, roll,
//        settle), <= 5 attempts.
//
// Every call is the deployed contract's (WorldRegistry, FamilyTracks,
// CommunityCampaign, InvertedGhost, Workshop). The twin (scratch
// igc/study.py + cctwin.py) reproduces the PROBE / LIFE lines seed for seed and
// re-scores each GHOST line from its logged seed block hash.
//
// Output:
//   PROBE|w|line|seed|life|rung|races|passed|graduated|n|gas
//   TRAIN|gas                       (one 16-race train tx, the first of each run)
//   LIFE|w|line|seed|life|ok|races
//   GHOST|line|seed|attempt|blockhash|wins|certified|gas
//   DONE|line|seed|certified|lives|races
//
// Env: IGS_LINES (bitmask, default 7), IGS_SEED0 (700), IGS_NSEED (1), IGS_LIVES (8), IGS_CAP (800).

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {Bytes} from "../src/Bytes.sol";
import {IPetLens} from "../src/PetLens.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Workshop, IPocketGP} from "../src/Workshop.sol";
import {WorldRegistry, IFamilyDraws} from "../src/WorldRegistry.sol";
import {CampaignLib} from "../src/CampaignLib.sol";
import {
    CommunityCampaign, IWorldRegistryRead, ICCPetNFT, ICampaignBuds, IInvertedGhostHook
} from "../src/CommunityCampaign.sol";
import {InvertedGhost, IIGRegistry, IIGPublisher, IIGTracks, IIGPetNFT, IIGBuds} from "../src/InvertedGhost.sol";
import {FamilyTracks} from "../src/FamilyTracks.sol";
import {FlowTracks} from "../script/FlowTracks.sol";
import {IGMiniTrial} from "./IGMiniTrial.sol";
import {CurriculumGate, ICurriculumArm} from "../src/CurriculumGate.sol";

contract IGGatePathSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    PetNFT petNFT;
    Bytes bytesTok;
    Workshop shop;
    WorldRegistry reg;
    FamilyTracks fam;
    CommunityCampaign cc;
    InvertedGhost ig;
    string json;
    uint32 open;
    uint32 entry;
    uint32 cap;
    uint32 lives;
    address carol = address(0xCA201); // the IG poster
    address alice = address(0xA11CE); // the entry author

    uint16 constant MULT = 13_000; // §12.1: TIME_BAR 1.30x

    function setUp() public {
        vm.warp(1_800_000_000);
        vm.roll(100);
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        petNFT = new PetNFT(address(this));
        bytesTok = new Bytes(address(this));
        shop = new Workshop(tm, engine, IPocketGP(address(0)), bytesTok, IPetLens(address(0)));
        tm.setAuthor(address(shop), true);
        reg = new WorldRegistry(shop, IERC20(address(0)), address(0));
        fam = new FamilyTracks(tm);
        tm.setAuthor(address(fam), true);
        reg.setFamilyTracks(IFamilyDraws(address(fam)));
        cc = new CommunityCampaign(engine, IWorldRegistryRead(address(reg)), ICCPetNFT(address(petNFT)), ICampaignBuds(address(0)));
        ig = new InvertedGhost(
            engine,
            IIGRegistry(address(reg)),
            IIGPublisher(address(shop)),
            IIGTracks(address(tm)),
            IIGPetNFT(address(petNFT)),
            IIGBuds(address(cc)),
            IIGBuds(address(0)),
            IERC20(address(bytesTok)),
            IERC20(address(bytesTok)),
            true
        );
        cc.setInvertedGhost(IInvertedGhostHook(address(ig)));
        reg.setCurriculumArm(ICurriculumArm(address(cc)));
        engine.setCaller(address(cc), true);
        engine.setCaller(address(ig), true);
        engine.setCaller(address(this), true); // founder brains + Genesis starters

        // the IG (world 1): carol's Workshop mini-trial, TIME_BAR 1.30x, free
        (uint8 w, uint8 h, bytes memory t) = IGMiniTrial.tiles();
        vm.prank(carol);
        uint256 idx = shop.publish(w, h, t, bytes32("ig mini trial"));
        (Workshop.Entry memory e,) = shop.get(idx);
        vm.prank(carol);
        open = reg.registerOpenWorld(e.trackId, 400, 100, 100, "IG");
        InvertedGhost.GhostSpec memory s;
        s.multipleBps = MULT;
        InvertedGhost.Terms memory terms;
        vm.prank(carol);
        ig.postChallenge(open, s, terms);

        // the GATED entry (world 2): the W1 lessons as FLOW family draws
        uint256[] memory rungs = new uint256[](3);
        rungs[0] = fam.draw(1, FlowTracks.KIND_TURNS, 16);
        rungs[1] = fam.draw(1, FlowTracks.KIND_J3, 25);
        rungs[2] = fam.draw(1, FlowTracks.KIND_GOO, 9);
        uint16[] memory fams = new uint16[](3);
        uint8[3] memory kinds = [FlowTracks.KIND_TURNS, FlowTracks.KIND_J3, FlowTracks.KIND_GOO];
        for (uint256 i; i < 3; i++) {
            fam.buildPool(1, kinds[i]);
            fams[i] = uint16(256) | kinds[i];
        }
        CurriculumGate memory g = CurriculumGate(6, 8, 0, 4, 15_000, 3_125);
        vm.prank(alice);
        entry = reg.registerEntryWorld(open, rungs, "W1 lessons, gated", fams, g); // armed in this tx
        ig.enroll(entry);

        json = vm.readFile("script/data/genesis-stars.json");
        cap = uint32(vm.envOr("IGS_CAP", uint256(800)));
        lives = uint32(vm.envOr("IGS_LIVES", uint256(8)));
        console2.log(string.concat("WORLDS|", vm.toString(open), "|", vm.toString(entry), "|trialTrack|", vm.toString(e.trackId)));
        console2.log(string.concat("TRIALTILES|", vm.toString(w), "|", vm.toString(h), "|", vm.toString(t)));
        for (uint256 i; i < 3; i++) {
            uint256[] memory pool = cc.probePoolOf(entry, i);
            console2.log(string.concat("POOL|", vm.toString(i), "|", vm.toString(pool.length)));
        }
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
        return address(uint160(uint256(keccak256(abi.encodePacked("IGGate.player", line, s)))));
    }

    function walkSeed(uint32 w, uint256 line, uint256 s, uint256 life) public pure returns (uint32) {
        return uint32(uint256(keccak256(abi.encodePacked("IGGate.walk", w, line, s, life))));
    }

    struct Run {
        uint256 line;
        uint256 s;
        address p;
        uint256 pet;
        uint256 life;
        uint32 total;
    }

    function _curriculum(Run memory u) internal returns (bool) {
        for (uint256 rung; rung < 3; rung++) {
            uint32 spent;
            while (true) {
                uint256 g0 = gasleft();
                vm.prank(u.p);
                cc.train(entry, 0, rung, 16);
                if (u.total == 0) console2.log(string.concat("TRAIN|", vm.toString(g0 - gasleft())));
                spent += 16;
                u.total += 16;
                g0 = gasleft();
                vm.prank(u.p);
                (bool ok, bool gr, uint16[] memory st,) = cc.probe(entry, 0, rung);
                uint256 used = g0 - gasleft();
                (,, uint32 races,,) = cc.budInfo(u.p, entry, 0);
                console2.log(
                    string.concat(
                        "PROBE|", vm.toString(entry), "|", vm.toString(u.line), "|", vm.toString(u.s), "|", vm.toString(u.life),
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

    function _ghost(Run memory u, uint256 attempt) internal returns (bool cert) {
        vm.prank(u.p);
        cc.commitGhostTrial(entry, 0);
        (,, uint64 tb,,) = cc.budDetail(u.p, entry, 0);
        vm.roll(uint256(tb) + 1);
        bytes32 bh = blockhash(tb);
        uint256 g0 = gasleft();
        (bool settled, uint32 wins,, bool c) = cc.settleGhostTrial(u.p, entry, 0);
        uint256 used = g0 - gasleft();
        require(settled, "settled");
        cert = c;
        console2.log(
            string.concat(
                "GHOST|", vm.toString(u.line), "|", vm.toString(u.s), "|", vm.toString(attempt), "|", vm.toString(bh), "|",
                vm.toString(wins), "|", c ? "1" : "0", "|", vm.toString(used)
            )
        );
    }

    function test_path() public {
        uint256 mask = vm.envOr("IGS_LINES", uint256(7));
        uint256 s0 = vm.envOr("IGS_SEED0", uint256(700));
        uint256 ns = vm.envOr("IGS_NSEED", uint256(1));
        for (uint256 line; line < 3; line++) {
            if ((mask >> line) & 1 == 0) continue;
            for (uint256 s = s0; s < s0 + ns; s++) {
                Run memory u;
                u.line = line;
                u.s = s;
                u.p = player(line, s);
                u.pet = petNFT.mint(u.p);
                CampaignLib.bud(
                    engine, _founder(line), u.pet, uint32(uint256(keccak256(abi.encodePacked("PathSim.genesis", line, s))))
                );
                bool ok;
                for (u.life = 0; u.life < lives; u.life++) {
                    vm.prank(u.p);
                    cc.budFromPet(entry, 0, u.pet, walkSeed(entry, line, s, u.life));
                    if (u.life == 0) {
                        // THE TRIAL LOCK: no ghost trial before every rung graduated
                        vm.prank(u.p);
                        vm.expectRevert(CommunityCampaign.TrialLocked.selector);
                        cc.commitGhostTrial(entry, 0);
                    }
                    uint32 before = u.total;
                    ok = _curriculum(u);
                    console2.log(
                        string.concat(
                            "LIFE|", vm.toString(entry), "|", vm.toString(line), "|", vm.toString(s), "|", vm.toString(u.life), "|",
                            ok ? "1" : "0", "|", vm.toString(u.total - before)
                        )
                    );
                    if (ok) break;
                }
                bool cert;
                if (ok) {
                    for (uint256 a = 1; a <= 5 && !cert; a++) cert = _ghost(u, a);
                }
                console2.log(
                    string.concat(
                        "DONE|", vm.toString(line), "|", vm.toString(s), "|", cert ? "1" : "0", "|", vm.toString(u.life + 1), "|",
                        vm.toString(u.total)
                    )
                );
            }
        }
    }
}
