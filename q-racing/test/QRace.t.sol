// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PocketGP} from "../src/PocketGP.sol";
import {Bytes} from "../src/Bytes.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {Standings} from "../src/Standings.sol";
import {PetLens} from "../src/PetLens.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TrackData} from "../script/TrackData.sol";
import {Vm} from "forge-std/Vm.sol";
import {ReplayLog} from "./ReplayLog.sol";

contract QRaceTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    PocketGP game;
    MockCDT cdt;
    Bytes token;
    PetLens lens;
    uint256 rookieTrack;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        cdt = new MockCDT();
        game = new PocketGP(engine, tm, IERC20(address(cdt)));
        tm.setGame(address(game));
        token = new Bytes(address(game));
        game.setToken(token);
        PetNFT petNFT = new PetNFT(address(game));
        game.setPetNFT(petNFT);
        lens = new PetLens(game, petNFT);
        Standings standings = new Standings();
        standings.setWriter(address(game), true);
        game.setStandings(standings);
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        rookieTrack = tm.addTrack(w, h, tiles);
    }

    // --- PRNG parity with the JS reference (values printed from node) ---
    function test_prng_parity() public {
        Harness hx = new Harness(tm);
        assertEq(hx.pr(12345, 100), 54);
        assertEq(hx.pr(0xffffffff, 5), 1);
        assertEq(hx.mix(1, 2), 1408362973);
        assertEq(hx.mix(0xdeadbeef, 0x1234), 1909094485);
    }

    function test_track_bfs() public view {
        (uint8 w, uint8 h, uint16 fastest,,, bytes memory starts) = tm.getTrack(rookieTrack);
        assertEq(w, 9);
        assertEq(h, 9);
        assertEq(fastest, 10);      // matches JS buildTrack
        assertEq(starts.length / 2, 4);
    }

    // --- THE load-bearing test: the on-chain Q-learner must actually learn ---
    function test_learning_improves_finish() public {
        engine.setGame(address(this));
        uint256[] memory ids = new uint256[](1);
        ids[0] = 777;

        // untrained eval, Best strategy: expect mostly lost
        uint256 finBefore = _evalRaces(ids, 10, 5000);

        // 160 training races (the searched rookie budget), decorrelated seeds
        for (uint32 s = 0; s < 160; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            uint256 drop = uint256(s) * 8 / 10;
            cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.seed = uint32(uint256(keccak256(abi.encode(s))));
            cfg.alphaPpm = 100_000;
            engine.runRace(address(0xBEEF), ids, rookieTrack, cfg);
        }

        (uint32 states, uint32 conf,) = engine.brainStats(777);
        emit log_named_uint("states seen", states);
        emit log_named_uint("avg confidence", conf);
        assertGt(states, 5, "brain should have mapped states");

        uint256 finAfter = _evalRaces(ids, 10, 5000);
        emit log_named_uint("finishes before", finBefore);
        emit log_named_uint("finishes after", finAfter);
        assertGt(finAfter, finBefore, "training must improve finish rate");
        assertGe(finAfter, 8, "trained brain should finish nearly always");
    }

    function _evalRaces(uint256[] memory ids, uint256 n, uint32 seedBase) internal returns (uint256 finishes) {
        for (uint32 r = 0; r < n; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](1); // Best strategy
            cfg.seed = seedBase + r * 977;
            (, bool fin,) = engine.runRace(address(0xBEEF), ids, rookieTrack, cfg);
            if (fin) finishes++;
        }
    }

    // --- full game flow ---
    function test_game_flow() public {
        engine.setGame(address(game));
        // tier 0 config with 3 rivals
        PocketGP.Tier memory t;
        t.trackId = rookieTrack; t.par = 0;
        t.entry = 0;
        t.purse = [uint32(25), 12, 5, 2];
        t.rivalEpsPct = 4;
        t.rivalIds = [uint256(0x100001), 0x100002, 0x100003];
        game.setTier(0, t);
        game.trainRival(0, 0, 15, 1111, 90);
        game.trainRival(0, 1, 25, 2222, 90);
        game.trainRival(0, 2, 30, 3333, 90);

        address player = address(0xA11CE);
        _fund(player);
        vm.startPrank(player);
        uint256 pid = game.createPet("Bit");
        // hatch grants nothing now (arb-vector ruling); fund via the minter
        vm.stopPrank();
        assertEq(token.balanceOf(player), 0, "no starter grant");
        game.setTokenMinter(address(this), true);
        token.mint(player, 60);
        vm.startPrank(player);

        // train 40 races — unlimited, no energy gate
        for (uint32 i; i < 40; i++) {
            game.train(pid, 0);
            vm.warp(block.timestamp + 5);
        }
        assertEq(game.getPetByToken(pid).trainRaces, 40);

        // race the tier — should complete and pay out something
        vm.recordLogs();
        game.race(pid, 0, 909);
        (, , uint16 ticks, uint8 numCars, uint8 rank,,,,) = engine.getLastRace(player);
        (,, bytes memory pbp,) = ReplayLog.last(vm.getRecordedLogs());
        assertEq(numCars, 4);
        assertGt(ticks, 0);
        assertEq(pbp.length, (uint256(ticks) + 1) * 4 * 3);
        assertLt(rank, 4);

        // feeding refreshes satiation and costs Bytes
        vm.warp(block.timestamp + 60 minutes);
        PetLens.Card memory cardHungry = lens.getPetCard(pid);
        assertLe(cardHungry.moodLvl, 2, "should be peckish after 60min");
        uint256 balBefore = token.balanceOf(player);
        game.feed(pid);
        assertLt(token.balanceOf(player), balBefore);
        PetLens.Card memory cardFed = lens.getPetCard(pid);
        assertGe(cardFed.moodLvl, 3, "fed pet should be happy");
        vm.stopPrank();
    }

    /// hatching costs CDT now, so every test player needs a balance + allowance
    function _fund(address who) internal {
        cdt.mint(who, 1000 ether);
        vm.prank(who);
        cdt.approve(address(game), type(uint256).max);
    }

    // movement edge: cars never leave bounds or sit on walls in the play-by-play
    function test_pbp_positions_valid() public {
        engine.setGame(address(this));
        uint256[] memory ids = new uint256[](4);
        for (uint256 i; i < 4; i++) ids[i] = 50 + i;
        QRaceEngine.RaceCfg memory cfg;
        cfg.raceEps = new uint8[](4);
        cfg.raceEps[0] = 15; cfg.raceEps[1] = 15; cfg.raceEps[2] = 15; cfg.raceEps[3] = 15;
        cfg.seed = 31337;
        vm.recordLogs();
        engine.runRace(address(0xCAFE), ids, rookieTrack, cfg);
        (,, uint16 ticks, uint8 numCars,,,,,) = engine.getLastRace(address(0xCAFE));
        (,, bytes memory pbp,) = ReplayLog.last(vm.getRecordedLogs());
        (uint8 w, uint8 h,, bytes memory tiles,,) = tm.getTrack(rookieTrack);
        for (uint256 i; i < (uint256(ticks) + 1) * numCars; i++) {
            uint8 x = uint8(pbp[i * 3]);
            uint8 y = uint8(pbp[i * 3 + 1]);
            assertLt(x, w);
            assertLt(y, h);
            assertEq(uint8(tiles[uint256(y) * w + x]) & 1, 0, "car on a wall tile");
        }
    }
}

contract Harness is QRaceEngine {
    constructor(TrackManager tm) QRaceEngine(tm) {}
    function pr(uint32 s, uint32 m) external pure returns (uint32) { return pseudoRandom(s, m); }
    function mix(uint32 a, uint32 b) external pure returns (uint32) { return mixSeed(a, b); }
}
