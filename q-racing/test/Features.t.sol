// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PocketGP} from "../src/PocketGP.sol";
import {Bytes} from "../src/Bytes.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {Standings} from "../src/Standings.sol";
import {DailyMaze} from "../src/DailyMaze.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MazeGen, Learnability} from "../src/MazeGen.sol";
import {TrackData} from "../script/TrackData.sol";

contract FeaturesTest is Test {
    TrackManager tm; QRaceEngine engine; PocketGP game; Bytes token; MockCDT cdt;
    Standings standings;
    address alice = address(0xA11CE);
    address bob = address(0xB0B);

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        cdt = new MockCDT();
        game = new PocketGP(engine, tm, IERC20(address(cdt)));
        engine.setGame(address(game));
        tm.setGame(address(game));
        token = new Bytes(address(game));
        game.setToken(token);
        PetNFT petNFT = new PetNFT(address(game));
        game.setPetNFT(petNFT);
        standings = new Standings();
        standings.setWriter(address(game), true);
        game.setStandings(standings);
        DailyMaze dm = new DailyMaze(tm);
        tm.setAuthor(address(dm), true);   // may register the daily track
        game.setDaily(dm);
        // Starter BYTES are gone (arb-vector ruling): tests that stake/spend
        // BYTES fund through the token's game/minter mint path instead.
        game.setTokenMinter(address(this), true);

        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        uint256 id = tm.addTrack(w, h, tiles);
        PocketGP.Tier memory t;
        t.trackId = id; t.par = 0;
        t.entry = 0;
        t.purse = [uint32(25), 12, 5, 2];
        t.rivalEpsPct = 24;
        t.rivalIds = [uint256(0xA000), 0xA001, 0xA002];
        game.setTier(0, t);
        vm.warp(1_800_000_000);
    }

    // --- the on-chain maze generator must produce a VALID, solvable maze ---
    function test_daily_maze_generates_valid_track() public {
        for (uint32 d = 0; d < 6; d++) {
            uint32 seed = uint32(uint256(keccak256(abi.encodePacked("daily", d))));
            bytes memory tiles = MazeGen.generate(11, 11, seed);
            assertEq(tiles.length, 121);
            // addTrack itself enforces: >=1 finish, >=1 start, every start reaches a finish
            uint256 id = tm.addTrack(11, 11, tiles);
            (,, uint16 par,,, bytes memory starts) = tm.getTrack(id);
            assertGt(par, 0, "must have a real par");
            assertEq(starts.length / 2, 4, "four start tiles");
        }
    }

    function test_daily_is_same_for_everyone_and_once_per_day() public {
        _fund(alice); _fund(bob);
        vm.prank(alice); uint256 idA = game.createPet("A");
        vm.prank(bob); uint256 idB = game.createPet("B");
        uint256 t1 = game.daily().rollDailyMaze();
        uint256 t2 = game.daily().rollDailyMaze();      // idempotent
        assertEq(t1, t2, "same track all day");

        // retry freely; the reward lands at most once per day
        uint256 b0 = token.balanceOf(alice);
        vm.prank(alice); game.runDaily(idA);
        vm.prank(alice); game.runDaily(idA);
        vm.prank(alice); game.runDaily(idA);
        assertLe(token.balanceOf(alice) - b0, game.DAILY_REWARD() * 2, "daily pays once");

        vm.prank(bob); game.runDaily(idB);       // a different player still can

        skip(1 days);
        vm.prank(alice); game.runDaily(idA);     // tomorrow is a fresh maze + claim
        assertTrue(game.dailyTrackOf(game.today()) != t1, "new day, new maze");
    }

    /// The daily maze must be admitted only if it passes the learnability bar,
    /// and the roll must stay deterministic (same maze for everyone, any day).
    function test_daily_maze_passes_learnability_bar() public {
        uint256 passed;
        for (uint32 k; k < 8; k++) {
            skip(1 days);
            uint256 id = game.daily().rollDailyMaze();
            (uint8 w, uint8 h,, bytes memory tiles,,) = tm.getTrack(id);
            uint256 a = Learnability.aliasPct(tiles, w, h);
            assertEq(a, game.daily().lastDailyAlias(), "recorded score matches the admitted maze");
            // the admitted maze must be the BEST of the seeds tried that day —
            // not merely a maze that happened to be generated
            uint256 best = 101;
            for (uint256 att; att < game.daily().MAX_ROLL_ATTEMPTS(); att++) {
                uint32 sd = uint32(uint256(keccak256(abi.encodePacked("maze-runners-daily", game.today(), att))));
                uint256 ca = Learnability.aliasPct(MazeGen.generate(11, 11, sd), 11, 11);
                if (ca < best) best = ca;
                if (ca <= game.daily().MAX_ALIAS_PCT()) break;
            }
            assertEq(a, best, "admitted maze is the most learnable candidate");
            passed += a <= game.daily().MAX_ALIAS_PCT() ? 1 : 0;
        }
        emit log_named_uint("days clearing the bar (of 8)", passed);
        assertGe(passed, 6, "re-rolling should clear the bar on most days");
    }

    function test_learnability_rejects_a_known_bad_maze() public pure {
        // the metric must actually be capable of failing something
        uint256 worst;
        uint256 best = 100;
        for (uint32 seed = 1; seed < 40; seed += 3) {
            bytes memory t = MazeGen.generate(11, 11, seed);
            uint256 a = Learnability.aliasPct(t, 11, 11);
            if (a > worst) worst = a;
            if (a < best) best = a;
        }
        assertGt(worst, 25, "some raw seeds must fail the bar (else it is vacuous)");
        assertLe(best, 25, "and some must pass (else the daily could never roll)");
    }

    // --- the Ghost must be capped to one battle per day (else it is an EV printer) ---
    function test_ghost_pays_once_per_day_but_retries_are_free() public {
        _fund(alice);
        vm.startPrank(alice);
        uint256 idA = game.createPet("A");
        vm.stopPrank();
        token.mint(alice, 60);   // replaces the deleted hatch grant
        vm.startPrank(alice);
        for (uint32 i; i < 20; i++) game.train(idA, 0);
        // You stake every attempt; the payout lands once a day, and the
        // multiplier decays so grinding retries stops being worth it.
        uint256 stake = 5;
        assertEq(game.ghostMultPct(alice), 180, "first attempt pays the best rate");
        uint256 before = token.balanceOf(alice);
        uint256 staked;
        // commit-then-reveal: each attempt burns the stake now and races on the
        // hash of a future block (see SeedCommit.t.sol for the seeding tests).
        for (uint256 i; i < 6; i++) {
            game.challengeGhost(idA, 0, stake); staked += stake;
            (,, uint64 tb,,,,) = game.ghostCommits(alice);
            vm.roll(uint256(tb) + 1);
            game.settleGhost(alice);
        }
        assertEq(game.ghostMultPct(alice), 100, "multiplier decays to the floor");

        uint256 bal = token.balanceOf(alice);
        // every attempt burned a stake; at most ONE payout landed
        uint256 maxPayout = stake * 180 / 100;
        assertLe(bal, before - staked + maxPayout, "cannot out-earn one capped payout per day");

        skip(1 days);
        assertEq(game.ghostMultPct(alice), 180, "rate resets tomorrow");
        vm.stopPrank();
    }

    // --- the Ghost actually learns from players training ---
    function test_ghost_trains_alongside_players() public {
        (uint32 before,,) = engine.brainStats(game.GHOST_ID());
        assertEq(before, 0);
        _fund(alice);
        vm.startPrank(alice);
        uint256 idA = game.createPet("A");
        for (uint32 i; i < 60; i++) game.train(idA, 0);
        vm.stopPrank();
        (uint32 afterStates,,) = engine.brainStats(game.GHOST_ID());
        assertGt(afterStates, 0, "ghost should have learned from player training");
        assertEq(game.ghostRaces(), 60);
    }

    // --- leaderboard ranks by best steps, dedupes per player ---
    function test_leaderboard() public {
        _fund(alice);
        vm.startPrank(alice);
        uint256 idA = game.createPet("A");
        for (uint32 i; i < 160; i++) game.train(idA, 0);
        for (uint32 r; r < 4; r++) game.race(idA, 0, r);
        vm.stopPrank();
        (address[] memory who, uint16[] memory steps) = standings.leaderboard(0);
        assertGt(who.length, 0, "board should have an entry");
        assertEq(who.length, 1, "one player = one row, not one per race");
        for (uint256 i = 1; i < steps.length; i++) assertLe(steps[i - 1], steps[i], "sorted ascending");
        emit log_named_uint("alice best steps", steps[0]);
    }

    // --- BYTES is a real token: minted on payout, burned on spend ---
    function test_token_mint_and_burn() public {
        _fund(alice);
        vm.startPrank(alice);
        uint256 idA = game.createPet("A");
        // hatch no longer grants BYTES (arb-vector ruling) — fund explicitly
        vm.stopPrank();
        assertEq(token.balanceOf(alice), 0, "hatch mints nothing");
        assertEq(token.totalSupply(), 0);
        token.mint(alice, 60);
        vm.startPrank(alice);
        uint256 before = token.balanceOf(alice);
        game.feed(idA);
        assertEq(token.balanceOf(alice), before - 10, "feeding burns");
        // winnings mint
        for (uint32 i; i < 160; i++) game.train(idA, 0);
        uint256 preRace = token.balanceOf(alice);
        game.race(idA, 0, 1);
        assertGt(token.balanceOf(alice), preRace, "a race pays out");
        vm.stopPrank();
        // and it is transferable
        vm.prank(alice); token.transfer(bob, 1);
        assertEq(token.balanceOf(bob), 1);
    }

    /// hatching costs CDT now, so every test player needs a balance + allowance
    function _fund(address who) internal {
        cdt.mint(who, 1000 ether);
        vm.prank(who);
        cdt.approve(address(game), type(uint256).max);
    }
}
