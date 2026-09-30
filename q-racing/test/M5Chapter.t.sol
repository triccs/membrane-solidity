// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// M5 "SIGNS & MIRRORS" CHAPTER — registered-content regression (DEFAULT profile).
//
// The M5 rung type is MirrorChapter (a quality-gated flash-card rung bound to a
// WorldCampaign world). This suite registers the ACTUAL W1 M5 content through
// script/ContentBuilder.buildM5 (the same builder RegisterWorlds.s.sol calls)
// and pins the gate's discrimination with the MEASURED bar (115, both mirrors,
// finding #14):
//   - a READER passes: the NN words of a reader produced ON THE PRODUCT PATH by
//     test/MirrorChapterSim.t.sol (bud -> rookie rung -> flash cards -> exam,
//     re-imprint by rebirth) are loaded into the SAME bud carId (identical
//     deploy layout below) — test/fixtures/m5-reader.json (sim slot 1,
//     imprint 0: rookie 80 races, 120 flash-card races, exam L 100 / R 102 —
//     finding #14's 102/102 reproduced through the shipped rung type);
//   - a BLIND pet fails: tabular brains cannot see the realm channel, so the
//     flag-aliased junction gives a fixed turn — one mirror pays the +2/junction
//     detour (>115) no matter how long it drills the flash cards;
//   - a MEMORIZER fails: drilled on ONE member until it finishes, it aces that
//     member and pays the detour (or loops) on the mirror;
//   - re-imprint (rebirth) resets the chapter record; wrong-world buds are
//     refused.

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {MirrorChapter} from "../src/MirrorChapter.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TrackData} from "../script/TrackData.sol";
import {ContentBuilder} from "../script/ContentBuilder.sol";

/// Shared deploy layout for the regression AND the product-path sim — the bud
/// carId (keccak of player/world/slot) and every track id must be identical
/// in both so a sim-produced reader loads into the same brain slot.
abstract contract M5Fixture is Test {
    TrackManager tm;
    QRaceEngine engine;
    PetNFT petNFT;
    WorldCampaign wc;
    MirrorChapter mc;
    MockUSDC usdc;
    uint256 rookie;
    uint32 w1;
    uint32 cid;
    uint256 petId;   // NN (kind 2) root pet
    ContentBuilder.M5Result m5;

    function setUp() public virtual {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        petNFT = new PetNFT(address(this));
        usdc = new MockUSDC();
        wc = new WorldCampaign(engine, IPetNFTView(address(petNFT)), IERC20(address(usdc)), address(0x7EA5));
        mc = new MirrorChapter(engine, wc);
        engine.setCaller(address(wc), true);
        engine.setCaller(address(mc), true);
        engine.setCaller(address(this), true);

        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        rookie = tm.addTrack(w, h, tiles);
        (uint8 pw, uint8 ph, bytes memory pt) = TrackData.ROOKIE_PAVED();
        uint256 trial = tm.addTrack(pw, ph, pt); // tile-distinct trial
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = rookie;
        w1 = wc.registerWorld(rungs, trial, true);

        m5 = ContentBuilder.buildM5(tm, mc, w1);
        cid = m5.chapterId;

        petId = petNFT.mint(address(this));
        engine.setBrainKind(petId, 2, 0x5A5A);
        usdc.mint(address(this), 1e15);
        usdc.approve(address(wc), type(uint256).max);
    }

    /// The exam measure (MirrorChapter._examMean: 8 races, eps 4, DNF 100,
    /// seeds 70_000 + r*977, ext inputs on) on a bud.
    function probe(uint8 slot, uint256 trk) external returns (uint32 mx10) {
        (,,,, uint256 id) = wc.budInfo(address(this), w1, slot);
        return probeId(id, trk);
    }

    function probeId(uint256 id, uint256 trk) public returns (uint32 mx10) {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        uint32 total;
        for (uint32 r; r < 8; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](1);
            cfg.raceEps[0] = 4;
            cfg.seed = 70_000 + r * 977;
            cfg.nnExtInputs = true;
            (, bool fin, uint16 steps) = engine.runRace(address(this), ids, trk, cfg);
            total += fin ? steps : 100;
        }
        mx10 = total * 10 / 8;
    }
}

contract M5ChapterTest is M5Fixture {
    string constant FIXTURE = "test/fixtures/m5-reader.json";

    function test_m5_registered_shape() public view {
        (uint256[] memory A, uint256[] memory B, uint32 bar, bool live, uint256 evalIdx) = mc.chapterInfo(cid);
        assertEq(A.length, 4, "3 deck pairs + 1 held-out exam pair");
        assertEq(B.length, 4);
        assertEq(bar, 115, "MEASURED 1J quality bar (finding #14)");
        assertEq(bar, ContentBuilder.M5_QUALITY_BAR_X10);
        assertTrue(live);
        assertEq(evalIdx, 3, "exam = last pair");
        assertEq(mc.chapterWorld(cid), w1, "bound to W1");
        // exam pair is the measured 1-junction geometry (7 wide, 4 + 7 rows)
        (uint8 w, uint8 h,,,,) = tm.getTrack(A[3]);
        assertEq(w, 7);
        assertEq(h, 11, "1-junction signpost");
        assertTrue(tm.isRealm(A[3]) && tm.isRealm(B[3]), "realm channel tracks");
        // exam ids are fresh (never a deck id)
        for (uint256 i; i < 3; i++) {
            assertTrue(A[i] != A[3] && B[i] != B[3], "held-out exam is not a deck pair");
        }
    }

    function test_reader_passes_quality_gate() public {
        string memory json = vm.readFile(FIXTURE);
        uint8 slot = uint8(vm.parseJsonUint(json, ".slot"));
        uint8 kind = uint8(vm.parseJsonUint(json, ".kind"));
        uint256[] memory words = vm.parseJsonUintArray(json, ".words");
        wc.budFromPet(w1, slot, petId, 1);
        (,,,, uint256 carId) = wc.budInfo(address(this), w1, slot);
        assertEq(engine.brainKind(carId), kind, "fixture kind matches the bud");
        engine.setNNBrainWeights(carId, words); // the sim-produced reader, same carId
        (uint32 a, uint32 b, bool ok) = mc.passChapter(cid, w1, slot);
        assertLe(a, 115, "reader aces the correct-left mirror");
        assertLe(b, 115, "reader aces the correct-right mirror");
        assertTrue(ok, "a sign-reader passes the quality gate");
        assertTrue(mc.chapterPassed(address(this), cid, w1, slot));
    }

    function test_blind_tabular_fails_quality_gate() public {
        uint256 tabPet = petNFT.mint(address(this)); // kind 0 (tabular) — blind to the channel
        wc.budFromPet(w1, 5, tabPet, 77);
        // drill the measured flash card (deck pair 0) hard: 160 races
        for (uint256 i; i < 10; i++) mc.trainChapter(cid, w1, 5, 0, 16);
        (uint32 a, uint32 b, bool ok) = mc.passChapter(cid, w1, 5);
        assertFalse(ok, "a blind pet cannot ace both true mirrors");
        assertTrue(a > 115 || b > 115, "at least one mirror pays the detour");
        assertFalse(mc.chapterPassed(address(this), cid, w1, 5));
    }

    function test_memorizer_fails_quality_gate() public {
        uint256 tabPet = petNFT.mint(address(this));
        wc.budFromPet(w1, 6, tabPet, 88);
        (,,,, uint256 id) = wc.budInfo(address(this), w1, 6);
        // memorize ONE member (the exam's correct-left twin) until it finishes
        uint256 L = m5.pairsA[3];
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 s; s < 400; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            uint256 drop = uint256(s) * 8 / 10;
            cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.seed = 900 + s * 137;
            cfg.alphaPpm = 100_000;
            cfg.nnExtInputs = true;
            engine.runRace(address(this), ids, L, cfg);
            if (s % 40 == 39 && probeId(id, L) < 1000) break;
        }
        (uint32 a, uint32 b, bool ok) = mc.passChapter(cid, w1, 6);
        assertFalse(ok, "a memorizer fails the both-mirrors gate");
        assertTrue(b > 115 || a > 115, "the undrilled mirror is over the bar");
    }

    function test_reimprint_resets_chapter_record() public {
        wc.budFromPet(w1, 2, petId, 3);
        mc.trainChapter(cid, w1, 2, 0, 16);
        assertEq(mc.chapterRaces(address(this), cid, w1, 2), 16);
        uint32 g = wc.budGeneration(address(this), w1, 2);
        wc.budFromPet(w1, 2, petId, 4); // REBIRTH = the product's re-imprint
        assertEq(wc.budGeneration(address(this), w1, 2), g + 1);
        assertEq(mc.chapterRaces(address(this), cid, w1, 2), 0, "fresh chapter record after rebirth");
        assertFalse(mc.chapterPassed(address(this), cid, w1, 2));
        // delete + re-bud also bumps the generation (never reuses a record)
        wc.deleteBud(w1, 2);
        wc.budFromPet(w1, 2, petId, 5);
        assertEq(wc.budGeneration(address(this), w1, 2), g + 2);
    }

    function test_wrong_world_refused() public {
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = rookie;
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE_PAVED();
        uint32 w2 = wc.registerWorld(rungs, tm.addTrack(w, h, tiles), true);
        wc.budFromPet(w2, 0, petId, 9);
        vm.expectRevert(MirrorChapter.WrongWorld.selector);
        mc.trainChapter(cid, w2, 0, 0, 1);
        vm.expectRevert(MirrorChapter.WrongWorld.selector);
        mc.passChapter(cid, w2, 0);
        wc.budFromPet(w1, 0, petId, 9);
        vm.expectRevert(MirrorChapter.BadPair.selector);
        mc.trainChapter(cid, w1, 0, 3, 1); // the held-out exam pair is never trainable
    }
}
