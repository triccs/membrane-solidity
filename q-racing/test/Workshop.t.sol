// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PocketGP} from "../src/PocketGP.sol";
import {Bytes} from "../src/Bytes.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {PetLens, IPetLens} from "../src/PetLens.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {Standings} from "../src/Standings.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Workshop, IPocketGP} from "../src/Workshop.sol";
import {MazeGen} from "../src/MazeGen.sol";
import {TrackData} from "../script/TrackData.sol";

contract WorkshopTest is Test {
    TrackManager tm; QRaceEngine engine; PocketGP game; Bytes token; MockCDT cdt;
    Workshop shop;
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
        PetLens lens = new PetLens(game, petNFT);
        Standings standings = new Standings();
        standings.setWriter(address(game), true);
        game.setStandings(standings);
        shop = new Workshop(tm, engine, IPocketGP(address(game)), token, IPetLens(address(lens)));
        tm.setAuthor(address(shop), true);
        engine.setCaller(address(shop), true);
        game.setTokenMinter(address(shop), true);   // burns race fee, mints author royalty
        game.setTokenMinter(address(this), true);   // let the test fund racers with BYTES

        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        uint256 id = tm.addTrack(w, h, tiles);
        PocketGP.Tier memory t;
        t.trackId = id; t.par = 0; t.entry = 0; t.purse = [uint32(25), 12, 5, 2];
        t.rivalEpsPct = 24; t.rivalIds = [uint256(0xA000), 0xA001, 0xA002];
        game.setTier(0, t);
        vm.warp(1_800_000_000);
    }

    /// a good maze publishes free, and records par + aliasing
    function test_publish_is_free_and_records_stats() public {
        (uint8 gw, uint8 gh, bytes memory good) = _goodMaze();
        vm.prank(alice);
        uint256 idx = shop.publish(gw, gh, good, bytes32("Alice Speedway"));
        (Workshop.Entry memory e, uint32 racers) = shop.get(idx);
        assertEq(e.author, alice);
        assertEq(e.name, bytes32("Alice Speedway"));
        assertGt(e.par, 0);
        assertLe(e.aliasPct, shop.MAX_ALIAS_PCT());
        assertEq(e.attempts, 0);
        assertEq(racers, 0);
        assertEq(token.balanceOf(alice), 0, "publishing costs no BYTES");
    }

    /// an unlearnable maze cannot be published at all
    function test_rejects_unlearnable_maze() public {
        bytes memory bad;
        uint256 worstAlias;
        for (uint32 s = 1; s < 60 && worstAlias <= shop.MAX_ALIAS_PCT(); s += 3) {
            bytes memory cand = MazeGen.generate(11, 11, s * 31, 0); // 0% extra openness = highly aliased
            (uint256 a,) = shop.check(11, 11, cand);
            if (a > worstAlias) { worstAlias = a; bad = cand; }
        }
        assertGt(worstAlias, shop.MAX_ALIAS_PCT(), "need a genuinely bad maze for this test");
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Workshop.TooAliased.selector, worstAlias, shop.MAX_ALIAS_PCT()));
        shop.publish(11, 11, bad, bytes32("Nope"));
    }

    /// a structurally broken maze is rejected by addTrack
    function test_rejects_unsolvable_maze() public {
        bytes memory allWall = new bytes(121);
        for (uint256 i; i < 121; i++) allWall[i] = bytes1(uint8(1));
        vm.prank(alice);
        vm.expectRevert();
        shop.publish(11, 11, allWall, bytes32("Solid"));
    }

    /// the curation data: attempts, finishes and UNIQUE racers
    function test_stats_drive_curation() public {
        (uint8 gw, uint8 gh, bytes memory good) = _goodMaze();
        vm.prank(alice);
        uint256 idx = shop.publish(gw, gh, good, bytes32("Track"));

        _fund(alice);
        token.mint(alice, 10);      // racing now costs RACE_FEE per attempt
        vm.startPrank(alice);
        uint256 aId = game.createPet("A");
        game.trainBatch(aId, 0, 20);
        shop.race(idx, aId, 1);
        shop.race(idx, aId, 2);          // same person twice
        vm.stopPrank();

        _fund(bob);
        token.mint(bob, 10);
        vm.startPrank(bob);
        uint256 bId = game.createPet("B");
        shop.race(idx, bId, 3);
        vm.stopPrank();

        (Workshop.Entry memory e, uint32 racers) = shop.get(idx);
        assertEq(e.attempts, 3, "every attempt counts");
        assertEq(racers, 2, "but unique racers dedupes");
        assertLe(e.finishes, e.attempts);

        // the chart reads in bulk
        (address[] memory a,, bytes32[] memory nm, uint32[] memory att, uint32[] memory fin,
         uint32[] memory rc, uint16[] memory best, uint16[] memory par,,,) = shop.page(0, 10);
        assertEq(a.length, 1);
        assertEq(a[0], alice);
        assertEq(nm[0], bytes32("Track"));
        assertEq(att[0], 3);
        assertEq(rc[0], 2);
        assertGt(par[0], 0);
        if (fin[0] > 0) assertGt(best[0], 0, "a finish records a best time");
    }

    /// Track royalties: the racer burns RACE_FEE, the author is minted
    /// AUTHOR_SHARE, net supply falls by 1, and page() surfaces the earned column.
    function test_race_pays_author_royalty_and_is_a_net_sink() public {
        (uint8 gw, uint8 gh, bytes memory good) = _goodMaze();
        vm.prank(alice);
        uint256 idx = shop.publish(gw, gh, good, bytes32("Track"));

        _fund(bob);
        token.mint(bob, 10);
        vm.startPrank(bob);
        uint256 bId = game.createPet("B");
        vm.stopPrank();

        uint256 bobBefore = token.balanceOf(bob);
        uint256 aliceBefore = token.balanceOf(alice);
        uint256 supplyBefore = token.totalSupply();

        vm.prank(bob);
        shop.race(idx, bId, 7);

        assertEq(token.balanceOf(bob), bobBefore - shop.RACE_FEE(), "racer pays RACE_FEE");
        assertEq(token.balanceOf(alice), aliceBefore + shop.AUTHOR_SHARE(), "author earns AUTHOR_SHARE");
        assertEq(supplyBefore - token.totalSupply(), shop.RACE_FEE() - shop.AUTHOR_SHARE(), "net supply -1 per race");

        (Workshop.Entry memory e,) = shop.get(idx);
        assertEq(e.earned, shop.AUTHOR_SHARE(), "get() reports earned");

        (,,,,,,,,,, uint256[] memory earned) = shop.page(0, 10);
        assertEq(earned[0], shop.AUTHOR_SHARE(), "page() returns the earned column");
    }

    /// An author racing their own track still pays: burns 2, receives 1 back,
    /// nets -1 — no free self-inflation.
    function test_author_self_race_still_costs_net_one() public {
        (uint8 gw, uint8 gh, bytes memory good) = _goodMaze();
        vm.prank(alice);
        uint256 idx = shop.publish(gw, gh, good, bytes32("Track"));

        _fund(alice);
        token.mint(alice, 10);
        vm.startPrank(alice);
        uint256 aId = game.createPet("A");
        uint256 before = token.balanceOf(alice);
        shop.race(idx, aId, 9);
        vm.stopPrank();

        assertEq(token.balanceOf(alice), before - (shop.RACE_FEE() - shop.AUTHOR_SHARE()), "author nets -1 on own track");
    }

    function test_publish_daily_limit_is_a_bloat_guard_not_a_fee() public {
        (uint8 gw, uint8 gh, bytes memory good) = _goodMaze();
        vm.startPrank(alice);
        for (uint256 i; i < shop.MAX_PUBLISH_PER_DAY(); i++) shop.publish(gw, gh, good, bytes32("t"));
        vm.expectRevert(Workshop.DailyPublishLimit.selector);
        shop.publish(gw, gh, good, bytes32("t"));
        skip(1 days);
        shop.publish(gw, gh, good, bytes32("t"));   // fresh day
        vm.stopPrank();
    }

    /// bulk training: one tx, and it rotates over unlocked circuits
    function test_train_batch() public {
        _fund(alice);
        vm.startPrank(alice);
        uint256 aId = game.createPet("A");
        uint16 fin = game.trainBatch(aId, 0, 20);
        PocketGP.Pet memory p = game.getPetByToken(aId);
        assertEq(p.trainRaces, 20, "20 races in a single transaction");
        assertLe(fin, 20);
        vm.expectRevert(PocketGP.BadCount.selector);
        game.trainBatch(aId, 0, 21);
        vm.stopPrank();
    }

    /// A track that clears EVERY publish gate: QMGOO is 13x13, 4 equidistant
    /// painted starts, par 10, one finish, aliasPct 0. Random MazeGen mazes now
    /// fail the H2 equidistant-4-start gate, so the fixture is a hand-authored
    /// compliant track.
    function _goodMaze() internal pure returns (uint8 w, uint8 h, bytes memory tiles) {
        return TrackData.QMGOO();
    }

    /// hatching costs CDT now, so every test player needs a balance + allowance
    function _fund(address who) internal {
        cdt.mint(who, 1000 ether);
        vm.prank(who);
        cdt.approve(address(game), type(uint256).max);
    }
}
