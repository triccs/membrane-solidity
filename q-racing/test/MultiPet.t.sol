// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PocketGP} from "../src/PocketGP.sol";
import {Bytes} from "../src/Bytes.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {DailyMaze} from "../src/DailyMaze.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TrackData} from "../script/TrackData.sol";

/// Multi-pet usage (owner ruling): gameplay is TOKEN-KEYED — a wallet plays
/// ANY pet it owns by passing its tokenId, with no setActivePet switching tx
/// (that whole register was deleted). These tests pin the three acceptance
/// behaviors: (1) two pets in one wallet play independently in the same block,
/// (2) the ownership guard rejects a non-owner on every gameplay entrypoint,
/// (3) a ghost commit made with pet A stays snapshotted to pet A even after
/// the wallet plays pet B in between — and only pet A's brain is frozen.
contract MultiPetTest is Test {
    TrackManager tm; QRaceEngine engine; PocketGP game; Bytes token; MockCDT cdt;
    PetNFT petNFT;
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
        petNFT = new PetNFT(address(game));
        game.setPetNFT(petNFT);
        DailyMaze dm = new DailyMaze(tm);
        tm.setAuthor(address(dm), true);
        game.setDaily(dm);
        // Starter BYTES are gone (arb-vector ruling): tests fund through the
        // token's game/minter mint path instead of a hatch grant.
        game.setTokenMinter(address(this), true);

        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        uint256 id = tm.addTrack(w, h, tiles);
        PocketGP.Tier memory t;
        t.trackId = id;
        t.purse = [uint32(25), 12, 5, 2];
        t.rivalEpsPct = 24;
        t.rivalIds = [uint256(0xA000), 0xA001, 0xA002];
        game.setTier(0, t);
        vm.warp(1_800_000_000);
    }

    function _fund(address who) internal {
        cdt.mint(who, 1000 ether);
        vm.prank(who);
        cdt.approve(address(game), type(uint256).max);
    }

    function _twoPets(address who) internal returns (uint256 a, uint256 b) {
        _fund(who);
        vm.startPrank(who);
        a = game.createPet("A");
        b = game.createPet("B");
        vm.stopPrank();
        token.mint(who, 1000);
    }

    // -- CHANGE 1: no starter grant — hatching mints ZERO BYTES ------------
    function test_hatch_grants_no_bytes() public {
        _fund(alice);
        vm.prank(alice);
        game.createPet("A");
        assertEq(token.balanceOf(alice), 0, "hatch must not grant BYTES (arb vector)");
    }

    // -- (1) two pets, one wallet, same block, zero switching txs ----------
    function test_two_pets_play_independently_same_block() public {
        (uint256 a, uint256 b) = _twoPets(alice);

        vm.startPrank(alice);
        // interleaved gameplay on both pets in the SAME block — no switch tx
        game.train(a, 0);
        game.train(b, 0);
        game.train(a, 0);
        game.feed(a);
        game.feed(b);
        game.race(a, 0, 12345);
        game.race(b, 0, 54321);
        game.rename(b, "Bee");
        game.buyTonic(a, 2);
        vm.stopPrank();

        PocketGP.Pet memory pa = game.getPetByToken(a);
        PocketGP.Pet memory pb = game.getPetByToken(b);
        assertEq(pa.trainRaces, 2, "pet A trained twice");
        assertEq(pb.trainRaces, 1, "pet B trained once");
        assertEq(pa.races, 1, "pet A raced once");
        assertEq(pb.races, 1, "pet B raced once");
        assertEq(pa.name, "A", "rename hit only pet B");
        assertEq(pb.name, "Bee", "pet B renamed");
        assertEq(game.tonics(a), 2, "consumables are per-pet");
        assertEq(game.tonics(b), 0, "pet B bought none");
    }

    // -- (2) the ownership guard on every gameplay entrypoint --------------
    function test_non_owner_reverts_everywhere() public {
        (uint256 a,) = _twoPets(alice);
        token.mint(bob, 1000);

        vm.startPrank(bob);
        vm.expectRevert(PocketGP.NotOwner.selector);
        game.train(a, 0);
        vm.expectRevert(PocketGP.NotOwner.selector);
        game.trainBatch(a, 0, 3);
        vm.expectRevert(PocketGP.NotOwner.selector);
        game.feed(a);
        vm.expectRevert(PocketGP.NotOwner.selector);
        game.race(a, 0, 1);
        vm.expectRevert(PocketGP.NotOwner.selector);
        game.raceWithItems(a, 0, 1, false, false);
        vm.expectRevert(PocketGP.NotOwner.selector);
        game.rename(a, "stolen");
        vm.expectRevert(PocketGP.NotOwner.selector);
        game.clearHead(a);
        vm.expectRevert(PocketGP.NotOwner.selector);
        game.challengeGhost(a, 0, 10);
        vm.expectRevert(PocketGP.NotOwner.selector);
        game.runDaily(a);
        vm.expectRevert(PocketGP.NotOwner.selector);
        game.runDailyWagered(a, 10);
        vm.expectRevert(PocketGP.NotOwner.selector);
        game.buyTonic(a, 1);
        vm.expectRevert(PocketGP.NotOwner.selector);
        game.buyTread(a, 1);
        vm.expectRevert(PocketGP.NotOwner.selector);
        game.buyUpgrade(a, 0);
        vm.expectRevert(PocketGP.NotOwner.selector);
        game.buyPaint(a, 1);
        vm.expectRevert(PocketGP.NotOwner.selector);
        game.setScoutable(a, false);
        vm.stopPrank();

        // a never-minted id fails in the NFT (NotMinted), not silently
        vm.prank(alice);
        vm.expectRevert(PetNFT.NotMinted.selector);
        game.feed(999);
    }

    // -- (3) ghost commit pins pet A; pet B keeps playing ------------------
    function test_ghost_commit_snapshots_pet_a_while_b_plays() public {
        (uint256 a, uint256 b) = _twoPets(alice);
        vm.roll(100);

        vm.prank(alice);
        game.challengeGhost(a, 0, 50);

        // committed pet A is frozen; the commit records A
        (,,,,, bool pending, uint256 playerId) = game.ghostCommits(alice);
        assertTrue(pending, "commit live");
        assertEq(playerId, a, "commit snapshotted pet A");
        assertTrue(game.brainCommitted(a), "pet A frozen");
        assertFalse(game.brainCommitted(b), "pet B free");

        vm.startPrank(alice);
        vm.expectRevert(PocketGP.GhostPending.selector);
        game.train(a, 0);
        vm.expectRevert(PocketGP.GhostPending.selector);
        game.clearHead(a);
        // ...but the SAME wallet keeps playing pet B, no switching tx
        game.train(b, 0);
        game.race(b, 0, 777);
        game.clearHead(b);
        vm.stopPrank();

        // settle: the raced brain is the SNAPSHOTTED pet A, untouched by all
        // the pet-B activity above
        (,,,,, pending, playerId) = game.ghostCommits(alice);
        assertEq(playerId, a, "snapshot survived pet-B play");
        vm.roll(100 + game.GHOST_SETTLE_DELAY() + 1);
        (bool settled,) = game.settleGhost(alice);
        assertTrue(settled, "settled");
        assertFalse(game.brainCommitted(a), "pet A thawed after settle");
        (,,,,, pending,) = game.ghostCommits(alice);
        assertFalse(pending, "commit cleared");

        // and pet A is playable again immediately
        vm.prank(alice);
        game.train(a, 0);
    }
}
