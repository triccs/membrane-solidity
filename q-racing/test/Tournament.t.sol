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
import {Wagers, IGame} from "../src/Wagers.sol";
import {Tournament, IWagers, ITierSource} from "../src/Tournament.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TrackData} from "../script/TrackData.sol";

contract TournamentTest is Test {
    TrackManager tm; QRaceEngine engine; PocketGP game; Bytes token; MockCDT cdt;
    Wagers wag; Tournament cup;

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
        Standings st = new Standings();
        st.setWriter(address(game), true);
        game.setStandings(st);

        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        uint256 id = tm.addTrack(w, h, tiles);
        PocketGP.Tier memory t;
        t.trackId = id; t.par = 0; t.entry = 0; t.purse = [uint32(25), 12, 5, 2];
        t.rivalEpsPct = 24; t.rivalIds = [uint256(0xA000), 0xA001, 0xA002];
        game.setTier(0, t);

        wag = new Wagers(engine, token, IGame(address(game)), IPetLens(address(lens)));
        engine.setCaller(address(wag), true);
        game.setTokenMinter(address(wag), true);

        cup = new Tournament(token, IWagers(address(wag)), ITierSource(address(game)), IPetLens(address(lens)));
        wag.setScheduler(address(cup), true);
        game.setTokenMinter(address(cup), true);
        // Starter BYTES are gone (arb-vector ruling): fund test wallets
        // through the minter path instead of the deleted hatch grant.
        game.setTokenMinter(address(this), true);

        vm.warp(1_800_000_000);
        vm.roll(1000);
    }

    /// A HEALTHY racer (finish badge == 3) — registration now gates on it.
    /// Rookie skill is bimodal, so a brain either converges (finishes ~100% ->
    /// HEALTHY fast) or is a dud; on a dud we wipe the brain (clearHead
    /// reseeds) and retry. Bounded. Gameplay is token-keyed, so this returns
    /// both the wallet address and the minted pet's tokenId.
    function _racer(uint256 i) internal returns (address a, uint256 id) {
        a = address(uint160(0xF00D00 + i));
        cdt.mint(a, 1000 ether);
        token.mint(a, 1000);
        vm.startPrank(a);
        cdt.approve(address(game), type(uint256).max);
        id = game.createPet("r");
        for (uint256 att; att < 10; att++) {
            for (uint256 b; b < 5; b++) game.trainBatch(id, 0, 20);      // ~100 training races
            for (uint256 k; k < 14 && game.healthOfToken(id) != 3; k++) game.race(id, 0, uint32(0xACE + att * 131 + k));
            if (game.healthOfToken(id) == 3) break;
            game.clearHead(id);
        }
        vm.stopPrank();
        require(game.healthOfToken(id) == 3, "setup: racer never reached HEALTHY");
    }

    function _settleAll() internal {
        uint256[] memory p = cup.pendingMatches();
        if (p.length == 0) return;
        (,,,, uint64 sb,,,,) = wag.getMatch(p[0]);
        vm.roll(uint256(sb) + 1);
        for (uint256 i; i < p.length; i++) wag.settle(p[i]);
    }

    /// A MULTI-PET wallet: a HEALTHY champion plus a second, never-raced brain.
    function _twoPets(address who) internal returns (uint256 champ, uint256 weak) {
        cdt.mint(who, 1000 ether);
        token.mint(who, 1000);
        vm.startPrank(who);
        cdt.approve(address(game), type(uint256).max);
        champ = game.createPet("champ");
        for (uint256 att; att < 10; att++) {
            for (uint256 b; b < 5; b++) game.trainBatch(champ, 0, 20);
            for (uint256 k; k < 14 && game.healthOfToken(champ) != 3; k++) game.race(champ, 0, uint32(0xC0DE + att * 131 + k));
            if (game.healthOfToken(champ) == 3) break;
            game.clearHead(champ);
        }
        require(game.healthOfToken(champ) == 3, "setup: champion never reached HEALTHY");
        weak = game.createPet("weak");   // fresh, UNRATED, never touched again
        vm.stopPrank();
    }

    /// STAGE 2 bait-and-switch that used to exist here: a multi-pet wallet
    /// could register showing its healthy champion (activePetOf snapshotted at
    /// register), then setActivePet to a weak brain after the bracket started,
    /// racing the swapped-in bait instead. That whole mechanism (activePet +
    /// the address-taking register()) is DELETED: registerForToken commits an
    /// explicit CAR TOKEN at registration, one entry per fielder, with no
    /// wallet-level "active pet" left to swap afterward. This pins that the
    /// commitment is truly immutable: a second pet the wallet holds never
    /// enters the bracket, and every scheduled/settled match races only the
    /// tokens that were actually registered.
    function test_tournament_entry_is_token_snapshotted_immutable() public {
        address w = address(0xBA24);
        (uint256 champ, uint256 weak) = _twoPets(w);
        (address p1, uint256 p1Tok) = _racer(1);

        cup.create(0, 0);
        vm.prank(w);  cup.registerForToken(champ);
        vm.prank(p1); cup.registerForToken(p1Tok);
        assertEq(cup.entrantCount(), 2);
        cup.start();

        // the scheduled match races the committed tokens; the untouched
        // second pet was never registered and cannot appear anywhere
        uint256 wid = cup.pendingMatches()[0];
        (,,,,,,,, uint256 cA, uint256 cB) = wag.matches(wid);
        assertTrue(cA == champ || cB == champ, "committed champion token is in the match");
        assertTrue(cA != weak && cB != weak, "the untouched second pet never entered the bracket");

        _settleAll();
        cup.advanceRound();
        (Tournament.Status status,,,,,,,, uint256 championCar) = cup.cur();
        assertEq(uint8(status), uint8(Tournament.Status.Complete));
        assertTrue(championCar == champ || championCar == p1Tok, "champion car is one of the two committed brains, never the untouched pet");
    }

    /// A full 4-entrant bracket: 2 semis, 1 final, one champion.
    function test_runs_a_full_bracket() public {
        address[] memory rs = new address[](4);
        uint256[] memory ids = new uint256[](4);
        for (uint256 i; i < 4; i++) (rs[i], ids[i]) = _racer(i);

        cup.create(0, 10);
        for (uint256 i; i < 4; i++) { vm.prank(rs[i]); cup.registerForToken(ids[i]); }
        assertEq(cup.entrantCount(), 4);
        // snapshot balances AFTER entry fees are burned, so the delta is pure
        // prize (healthy racers earned rookie purses while converging, so their
        // starting balance is no longer a flat 60).
        uint256[4] memory balBefore;
        for (uint256 i; i < 4; i++) balBefore[i] = token.balanceOf(rs[i]);
        cup.start();

        assertEq(cup.pendingMatches().length, 2, "round 1 = two semis");
        _settleAll();
        cup.advanceRound();
        assertEq(cup.aliveList().length, 2, "two finalists");

        assertEq(cup.pendingMatches().length, 1, "round 2 = the final");
        _settleAll();
        cup.advanceRound();

        (Tournament.Status status,,,,,,, address champion,) = cup.cur();
        assertEq(uint8(status), uint8(Tournament.Status.Complete));
        assertTrue(champion != address(0), "we have a champion");
        // prize came out of the entry pool, minus rake — never from thin air
        uint256 pool = 40;
        uint256 prize = pool - pool * cup.RAKE_BPS() / 10_000;
        uint256 champBase;
        for (uint256 i; i < 4; i++) if (rs[i] == champion) champBase = balBefore[i];
        assertEq(token.balanceOf(champion), champBase + prize);
    }

    /// The Rust silently eliminated the unpaired racer. A bye must advance.
    function test_odd_entrant_gets_a_bye_not_elimination() public {
        address[] memory rs = new address[](3);
        uint256[] memory ids = new uint256[](3);
        for (uint256 i; i < 3; i++) (rs[i], ids[i]) = _racer(i);
        cup.create(0, 0);
        for (uint256 i; i < 3; i++) { vm.prank(rs[i]); cup.registerForToken(ids[i]); }
        cup.start();

        assertEq(cup.pendingMatches().length, 1, "one match, one bye");
        _settleAll();
        cup.advanceRound();
        // the bye racer plus the match winner = 2 finalists; nobody vanished
        assertEq(cup.aliveList().length, 2, "the odd racer survived");
    }

    /// A tournament must be a BYTES sink, not another faucet.
    function test_is_a_net_sink_not_a_faucet() public {
        address[] memory rs = new address[](4);
        uint256[] memory ids = new uint256[](4);
        for (uint256 i; i < 4; i++) (rs[i], ids[i]) = _racer(i);
        uint256 supplyBefore = token.totalSupply();

        cup.create(0, 10);
        for (uint256 i; i < 4; i++) { vm.prank(rs[i]); cup.registerForToken(ids[i]); }
        cup.start();
        _settleAll(); cup.advanceRound();
        _settleAll(); cup.advanceRound();

        assertLt(token.totalSupply(), supplyBefore, "entries burned exceed the prize minted");
        uint256 burned = 40 * cup.RAKE_BPS() / 10_000;
        assertEq(supplyBefore - token.totalSupply(), burned, "exactly the rake is destroyed");
    }

    /// Bracket matches are ordinary Wagers markets, so spectators can bet.
    function test_spectators_can_bet_on_a_bracket_match() public {
        address[] memory rs = new address[](2);
        uint256[] memory ids = new uint256[](2);
        for (uint256 i; i < 2; i++) (rs[i], ids[i]) = _racer(i);
        address fan = address(0xFA11);
        cdt.mint(fan, 1000 ether);
        token.mint(fan, 1000);
        vm.startPrank(fan);
        cdt.approve(address(game), type(uint256).max);
        game.createPet("fan");
        vm.stopPrank();

        cup.create(0, 0);
        for (uint256 i; i < 2; i++) { vm.prank(rs[i]); cup.registerForToken(ids[i]); }
        cup.start();
        uint256 wid = cup.pendingMatches()[0];

        vm.prank(fan);
        wag.bet(wid, true, 20);       // bet on the scheduled bracket match
        (,,,,,,,, uint256 poolB) = wag.getMatch(wid);
        assertEq(poolB, 0);

        _settleAll();
        (,,,,,, uint8 winnerIdx,,) = wag.getMatch(wid);
        vm.prank(fan);
        if (winnerIdx == 0) { assertGt(wag.claim(wid), 0, "backed the winner, got paid"); }
        else { vm.expectRevert(bytes("nothing")); wag.claim(wid); }
    }

    function test_cannot_advance_while_matches_are_unsettled() public {
        address[] memory rs = new address[](2);
        uint256[] memory ids = new uint256[](2);
        for (uint256 i; i < 2; i++) (rs[i], ids[i]) = _racer(i);
        cup.create(0, 0);
        for (uint256 i; i < 2; i++) { vm.prank(rs[i]); cup.registerForToken(ids[i]); }
        cup.start();
        vm.expectRevert(Tournament.MatchesPending.selector);
        cup.advanceRound();
    }
}
