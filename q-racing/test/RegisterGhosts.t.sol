// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// REGISTER-GHOSTS REGRESSION TEST — DEFAULT profile.
//
// Runs the exact script/GhostImport.sol core that script/RegisterGhosts.s.sol
// calls, on a fresh stack with the campaign worlds registered exactly as
// RegisterWorlds does (WorldBuilder.build + ContentBuilder.buildFarm +
// DailySpecs.registerAll), reading the shipped script/data/daily-ghosts.json.
// Asserts: every present ghost imports byte-exact (kind + words), becomes its
// world's dailyGhostOf; absent worlds stay solo; a W1 bud's claimDaily then
// races the ghost HEAD-TO-HEAD (DailyGhostRun) and the ghost's brain is not
// mutated by the race (noLearnMask 3 / training off).

import {Test, Vm} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {WorldLoops, IWorldCampaignView} from "../src/WorldLoops.sol";
import {WorldDailyMaze} from "../src/WorldDailyMaze.sol";
import {Bytes} from "../src/Bytes.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {WorldBuilder} from "../script/WorldBuilder.sol";
import {ContentBuilder} from "../script/ContentBuilder.sol";
import {DailySpecs} from "../script/DailySpecs.sol";
import {GhostImport} from "../script/GhostImport.sol";

contract RegisterGhostsTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    PetNFT petNFT;
    MockCDT usdc;
    WorldCampaign wc;
    WorldLoops wl;
    WorldDailyMaze dm;
    uint32[6] W;
    Bytes bytesTok;

    function setUp() public {
        vm.warp(20_700 days + 3_600);
        vm.roll(1000);
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        petNFT = new PetNFT(address(this));
        usdc = new MockCDT();
        wc = new WorldCampaign(engine, IPetNFTView(address(petNFT)), IERC20(address(usdc)), address(0xD15));
        bytesTok = new Bytes(address(this));
        wl = new WorldLoops(engine, IWorldCampaignView(address(wc)), bytesTok);
        engine.setCaller(address(this), true); // the ceremony's self-grant (RegisterGhosts.s.sol)
        engine.setCaller(address(wc), true);
        engine.setCaller(address(wl), true);
        bytesTok.setMinter(address(wl), true);
        dm = new WorldDailyMaze(tm);
        tm.setAuthor(address(dm), true);
        dm.setRoller(address(wl), true);
        wl.setDailyMaze(dm);
        WorldBuilder.BuildResult memory r = WorldBuilder.build(tm, wc);
        ContentBuilder.FarmResult memory f = ContentBuilder.buildFarm(tm, wc, r.world1Id);
        W = [r.world1Id, r.world2Id, r.world3Id, r.world4Id, r.world5Id, f.worldId];
        DailySpecs.registerAll(wl, W);
        for (uint256 i; i < 6; i++) wl.registerDaily(W[i], 10, true);
    }

    function _importAll() internal returns (bool[7] memory present) {
        string memory json = vm.readFile(GhostImport.DATA_PATH);
        for (uint256 i = 1; i <= 6; i++) {
            GhostImport.Ghost memory g = GhostImport.parse(vm, json, i);
            if (!g.present) continue;
            present[i] = true;
            uint256 carId = GhostImport.carIdOf(GhostImport.GHOST_CAR_BASE_DEFAULT, i);
            GhostImport.importGhost(engine, wl, W[i - 1], carId, g, uint32(uint256(keccak256(abi.encodePacked("DG", i)))));
            // byte-exact import
            (uint8 kind, uint256[] memory words) = engine.getNNBrain(carId);
            assertEq(kind, g.kind, "kind");
            assertEq(keccak256(abi.encode(words)), keccak256(abi.encode(g.words)), "words round-trip");
            assertGe(kind, 2, "an NN ghost (owner priority: kind 2+)");
            assertEq(wl.dailyGhostOf(W[i - 1]), carId, "registered as the daily ghost");
        }
    }

    function test_register_ghosts_after_deploy() public {
        bool[7] memory present = _importAll();
        // the shipped data carries the measured ghosts (research/dailies-difficulty.md §3)
        assertTrue(present[1] && present[2], "W1 + W2 ghosts shipped");
        assertTrue(present[5] && present[6], "W5 + W6 NN ghosts shipped (2026-09-30, after the NN carry/plot sense fix)");
        assertTrue(present[3] && present[4], "W3 + W4 kind-3 ghosts shipped (2026-09-30, after the kind-3 masked-training fix)");
        for (uint256 i = 1; i <= 6; i++) {
            if (!present[i]) assertEq(wl.dailyGhostOf(W[i - 1]), 0, "absent ghost: the daily stays solo");
        }
    }

    /// The shipped data is the 2026-10-04 re-pick (research/dailies-difficulty.md
    /// §7.8): one certified NN ghost per world, kinds 2 / 2 / 3 / 3 / 2 / 2.
    function test_ghosts_are_the_s7_picks() public view {
        string memory json = vm.readFile(GhostImport.DATA_PATH);
        string[6] memory tags = [
            "W1.CERT.balanced.30", "W2.CERT.ring.19", "W3.CERT.balanced.24", "W4.CERT.ring.35", "W5.CERT.ladder.39",
            "W6.CERT.ring.23"
        ];
        uint8[6] memory kinds = [2, 2, 3, 3, 2, 2];
        for (uint256 i = 1; i <= 6; i++) {
            string memory src = vm.parseJsonString(json, string.concat(".w", vm.toString(i), ".source"));
            bytes memory t = bytes(tags[i - 1]);
            bytes memory s = bytes(src);
            assertGe(s.length, t.length, "source tag");
            for (uint256 k; k < t.length; k++) assertEq(uint8(s[k]), uint8(t[k]), "the s7.8 pick");
            assertEq(GhostImport.parse(vm, json, i).kind, kinds[i - 1], "ghost kind");
        }
    }

    function test_daily_races_the_imported_ghost() public {
        _importAll();
        uint256 ghost = GhostImport.carIdOf(GhostImport.GHOST_CAR_BASE_DEFAULT, 1);
        (, uint256[] memory before) = engine.getNNBrain(ghost);
        // a W1 bud of the ladder founder line (the Genesis product path)
        address p = address(0xB0B);
        uint256 pet = petNFT.mint(p);
        string memory stars = vm.readFile("script/data/genesis-stars.json");
        string[] memory raw = vm.parseJsonStringArray(stars, ".ladder.words");
        uint256[] memory words = new uint256[](raw.length);
        for (uint256 i; i < raw.length; i++) words[i] = vm.parseUint(raw[i]);
        engine.setBrainKind(pet, 2, 1);
        engine.setNNBrainWeights(pet, words);
        usdc.mint(p, 10e6);
        vm.startPrank(p);
        usdc.approve(address(wc), type(uint256).max);
        wc.budFromPet(W[0], 0, pet, 7);
        vm.stopPrank();
        // the ghost race is the BYTES daily wager (claimDaily is solo): commit,
        // wait for the target block, settle permissionlessly
        bytesTok.mint(p, 10);
        vm.prank(p);
        wl.commitDailyWager(W[0], 0, 1);
        (,,, uint64 tb,,,,,) = wl.dailyWagers(p);
        vm.roll(uint256(tb) + 1);
        vm.recordLogs();
        (bool settled,) = wl.settleDailyWager(p);
        assertTrue(settled, "head-to-head vs the imported ghost settled");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = keccak256("DailyWagerSettled(address,uint32,uint32,uint256,bool,uint256,uint32,bool,uint256)");
        bool raced;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(wl) && logs[i].topics[0] == sig) raced = true;
        }
        assertTrue(raced, "head-to-head vs the imported ghost");
        (, uint256[] memory afterW) = engine.getNNBrain(ghost);
        assertEq(keccak256(abi.encode(afterW)), keccak256(abi.encode(before)), "ghost brain never mutated");
    }
}
