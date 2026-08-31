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

/// FINISH-RELIABILITY health badge + the wager/tournament gate built on it.
/// Research proved rookie skill is BIMODAL (research/photo-finish-live.md
/// appendix): a brain either converges and finishes ~100% or is a dud that
/// finishes ~0%, with nothing in between. So a pet has a reliability STATE, and
/// duds — which lose 100-0 — must never enter a wager.
contract HealthTest is Test {
    TrackManager tm; QRaceEngine engine; PocketGP game; Bytes token; MockCDT cdt;
    Wagers wag; Tournament cup;
    /// gameplay is token-keyed now: each test address owns exactly one pet
    mapping(address => uint256) internal petOf;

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

        // starter grant is gone — tests fund BYTES through the minter path
        game.setTokenMinter(address(this), true);

        vm.warp(1_800_000_000);
        vm.roll(1000);
    }

    // ------------------------------------------------------------ helpers
    function _mkFresh(address who) internal {
        cdt.mint(who, 1000 ether);
        vm.startPrank(who);
        cdt.approve(address(game), type(uint256).max);
        petOf[who] = game.createPet("p");
        vm.stopPrank();
        token.mint(who, 60);   // replaces the deleted hatch grant
    }

    /// Train + race an EXISTING pet until it grades HEALTHY (badge 3). Bimodal,
    /// so on a dud we wipe the brain (clearHead reseeds) and retry. Bounded.
    function _toHealthy(address who) internal {
        uint256 id = petOf[who];
        vm.startPrank(who);
        for (uint256 att; att < 10; att++) {
            for (uint256 b; b < 5; b++) game.trainBatch(id, 0, 20);      // ~100 training races
            for (uint256 i; i < 14 && game.healthOfToken(id) != 3; i++) game.race(id, 0, uint32(0xACE + att * 131 + i));
            if (game.healthOfToken(id) == 3) break;
            game.clearHead(id);
        }
        vm.stopPrank();
        require(game.healthOfToken(id) == 3, "setup: never reached HEALTHY");
    }

    function _healthy(address who) internal { _mkFresh(who); _toHealthy(who); }

    /// Manufacture a DUD (badge 1): a well-trained pet (>=60 train races) that
    /// still never finishes. At 60 training races a sizeable share of brains are
    /// duds (bimodal); train 60, race 8, retry with a fresh brain until one
    /// lands. Bounded.
    function _dud(address who) internal {
        _mkFresh(who);
        uint256 id = petOf[who];
        vm.startPrank(who);
        for (uint256 att; att < 20; att++) {
            for (uint256 b; b < 3; b++) game.trainBatch(id, 0, 20);     // trainRaces = 60
            for (uint256 i; i < 8; i++) game.race(id, 0, uint32(0xD0D + att * 71 + i));
            if (game.healthOfToken(id) == 1) break;
            game.clearHead(id);                                     // converged -> not a dud, retry
        }
        vm.stopPrank();
        require(game.healthOfToken(id) == 1, "setup: could not manufacture a DUD");
    }

    function _trainRacesOf(address who) internal view returns (uint32 tr) {
        return game.getPetByToken(petOf[who]).trainRaces;
    }

    // ------------------------------------------------------------ tests

    /// UNRATED -> MARGINAL -> HEALTHY as real (non-training) finishes accrue.
    function test_health_transitions_unrated_marginal_healthy() public {
        address who = address(0x77A1);
        _mkFresh(who);
        uint256 id = petOf[who];
        assertEq(game.healthOfToken(id), 0, "fresh pet is UNRATED");

        // Converge a brain but read the record from empty: after training the
        // record is still empty (UNRATED); the first race that FINISHES makes it
        // n=1/f=1 = MARGINAL. A dud's first race DNFs (still UNRATED) — reseed
        // (clearHead wipes brain AND record) and retry.
        vm.startPrank(who);
        bool converged;
        for (uint256 att; att < 12; att++) {
            for (uint256 b; b < 5; b++) game.trainBatch(id, 0, 20);
            assertEq(game.healthOfToken(id), 0, "UNRATED until a real race is recorded");
            game.race(id, 0, uint32(0xF1 + att));
            if (game.healthOfToken(id) == 2) { converged = true; break; }   // finished -> MARGINAL
            game.clearHead(id);
        }
        vm.stopPrank();
        assertTrue(converged, "brain converged");
        assertEq(game.healthOfToken(id), 2, "one real finish grades MARGINAL");
        assertEq(game.recentCount(id), 1, "exactly one race recorded");

        // Sustained finishes (>=4 races, >=75% finished) grade HEALTHY.
        vm.startPrank(who);
        for (uint256 i; i < 12 && game.healthOfToken(id) != 3; i++) game.race(id, 0, uint32(0xBEEF + i));
        vm.stopPrank();
        assertEq(game.healthOfToken(id), 3, "sustained finishes grade HEALTHY");
        assertGe(game.recentCount(id), 4, "window has >=4 races");
    }

    /// DUD: a well-trained pet (>=60 train races) that has not finished any of
    /// its last >=6 races — the measured "more training won't fix it" state.
    function test_dud_after_60_train_and_6_finishless() public {
        address who = address(0x77A3);
        _dud(who);
        assertEq(game.healthOfToken(petOf[who]), 1, "graded DUD");
        assertGe(_trainRacesOf(who), 60, ">=60 train races (well-trained)");
        assertGe(game.recentCount(petOf[who]), 6, ">=6 recent races");
        assertEq(game.recentFinishBits(petOf[who]), 0, "zero finishes in the window");
    }

    /// The DUD grade needs a full 6-race finishless window: 5 finishless races
    /// (even well-trained) are still UNRATED; the 6th tips it over.
    function test_dud_needs_six_finishless_races() public {
        address who = address(0x77A4);
        _mkFresh(who);
        uint256 id = petOf[who];
        vm.startPrank(who);
        bool got;
        for (uint256 att; att < 20; att++) {
            for (uint256 b; b < 3; b++) game.trainBatch(id, 0, 20);        // trainRaces = 60
            for (uint256 i; i < 5; i++) game.race(id, 0, uint32(0xB0B + att * 53 + i));   // only 5 races
            if (game.recentFinishBits(id) == 0) { got = true; break; }               // all 5 DNF -> dud brain
            game.clearHead(id);
        }
        vm.stopPrank();
        assertTrue(got, "manufactured a finishless brain");

        assertEq(game.recentCount(id), 5, "one short of the window");
        assertGe(_trainRacesOf(who), 60, "well-trained");
        assertEq(game.healthOfToken(id), 0, "5 finishless races -> still UNRATED, not DUD");

        vm.prank(who);
        game.race(id, 0, 0xFEED);                                      // the 6th finishless race
        assertEq(game.recentCount(id), 6);
        assertEq(game.healthOfToken(id), 1, "6th finishless race grades DUD");
    }

    /// clearHead wipes the finish record back to UNRATED (the badge described a
    /// brain that no longer exists).
    function test_clearHead_resets_record_to_unrated() public {
        address who = address(0x77A2);
        _healthy(who);
        uint256 id = petOf[who];
        assertEq(game.healthOfToken(id), 3, "HEALTHY before");
        assertGt(game.recentCount(id), 0, "record populated");

        vm.prank(who);
        game.clearHead(id);

        assertEq(game.recentCount(id), 0, "count wiped");
        assertEq(game.recentFinishBits(id), 0, "bits wiped");
        assertEq(game.healthOfToken(id), 0, "back to UNRATED");
    }

    // ---- the gate ---------------------------------------------------------

    /// openChallengeFor reverts NotRaceReady for a non-healthy (self-fielded)
    /// car and passes once it is HEALTHY.
    function test_openChallengeFor_gated_on_health() public {
        address a = address(0x9001);
        _mkFresh(a);                                    // UNRATED
        vm.prank(a);
        vm.expectRevert(Wagers.NotRaceReady.selector);
        wag.openChallengeFor(0, 10, petOf[a]);          // self-field isolates the health gate

        _toHealthy(a);
        vm.prank(a);
        uint256 id = wag.openChallengeFor(0, 10, petOf[a]);
        assertEq(id, 0, "HEALTHY car opens fine");
    }

    /// acceptFor reverts NotRaceReady for a non-healthy accepter and passes once
    /// it is HEALTHY.
    function test_acceptFor_gated_on_health() public {
        address opener = address(0x9002);
        address accepter = address(0x9003);
        _healthy(opener);
        _mkFresh(accepter);                             // UNRATED

        vm.prank(opener);
        uint256 id = wag.openChallengeFor(0, 10, petOf[opener]);
        vm.prank(accepter);
        vm.expectRevert(Wagers.NotRaceReady.selector);
        wag.acceptFor(id, petOf[accepter]);

        _toHealthy(accepter);
        vm.prank(accepter);
        wag.acceptFor(id, petOf[accepter]);
        (,,,,, Wagers.Status status,,,) = wag.getMatch(id);
        assertEq(uint8(status), uint8(Wagers.Status.Locked), "HEALTHY accepter locks the match");
    }

    /// registerFor reverts NotRaceReady for a non-healthy car and passes once it
    /// is HEALTHY.
    function test_registerFor_gated_on_health() public {
        address r = address(0x9004);
        _mkFresh(r);                                    // UNRATED
        cup.create(0, 0);
        vm.prank(r);
        vm.expectRevert(Tournament.NotRaceReady.selector);
        cup.registerForToken(petOf[r]);

        _toHealthy(r);
        vm.prank(r);
        cup.registerForToken(petOf[r]);
        assertEq(cup.entrantCount(), 1, "HEALTHY car registers fine");
    }
}
