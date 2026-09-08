// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PocketGP} from "../src/PocketGP.sol";
import {Bytes} from "../src/Bytes.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {PetLens, IPetLens} from "../src/PetLens.sol";
import {Breeding} from "../src/Breeding.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {Standings} from "../src/Standings.sol";
import {DailyMaze} from "../src/DailyMaze.sol";
import {Workshop, IPocketGP} from "../src/Workshop.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TrackData} from "../script/TrackData.sol";

/// Owner ruling 2026-08-30 (PLAYABLE-BUT-INERT): a retired-to-stud pet keeps
/// VENUE ACCESS FOR FUN but is economically + cognitively INERT — zero BYTES
/// payouts and a permanently FROZEN brain from every venue. This suite pins:
///   * retired pets CAN run ghost / free-daily / workshop, but earn nothing;
///   * their brain hash (movement Q + duel Blotto Q) is byte-identical
///     before and after any venue run;
///   * train / trainBatch / clearHead REVERT for retired pets;
///   * the WAGERED daily reverts outright (a wager needs a payout path);
///   * a NON-retired pet in the same venue still earns AND still learns;
///   * childCount increments for both parents on every breed.
contract RetiredInertTest is Test {
    TrackManager tm; QRaceEngine engine; PocketGP game; Bytes token; MockCDT cdt;
    PetNFT petNFT; PetLens lens; Breeding breeding; DailyMaze daily; Workshop shop;

    address alice = address(0xA11CE);
    address bob   = address(0xB0B);
    address carol = address(0xCA401);
    address rev   = address(0xFEE);

    uint256 wsTrack;   // a published workshop track index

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
        lens = new PetLens(game, petNFT);
        game.setRevDistributor(rev);
        Standings st = new Standings();
        st.setWriter(address(game), true);
        game.setStandings(st);

        daily = new DailyMaze(tm);
        tm.setAuthor(address(daily), true);
        game.setDaily(daily);

        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        uint256 id = tm.addTrack(w, h, tiles);
        PocketGP.Tier memory t;
        t.trackId = id; t.par = 0; t.entry = 0; t.purse = [uint32(25), 12, 5, 2];
        t.rivalEpsPct = 24; t.rivalIds = [uint256(0xA000), 0xA001, 0xA002];
        game.setTier(0, t);

        breeding = new Breeding(petNFT, game, engine, token, IERC20(address(cdt)), rev);
        game.setBreeding(address(breeding));
        engine.setCaller(address(breeding), true);
        game.setTokenMinter(address(breeding), true);

        shop = new Workshop(tm, engine, IPocketGP(address(game)), token, IPetLens(address(lens)));
        tm.setAuthor(address(shop), true);
        engine.setCaller(address(shop), true);
        game.setTokenMinter(address(shop), true);

        game.setTokenMinter(address(this), true);   // fund racers in tests

        vm.warp(1_800_000_000);
        vm.roll(1000);

        // Carol publishes a workshop track (author royalties flow to her).
        (uint8 gw, uint8 gh, bytes memory good) = TrackData.QMGOO();
        vm.prank(carol);
        wsTrack = shop.publish(gw, gh, good, bytes32("Carol Circuit"));
    }

    // --------------------------------------------------------------- helpers
    /// Train a fresh pet to HEALTHY (bimodal rookie skill -> bounded retry).
    function _healthy(address who, string memory name) internal returns (uint256 id) {
        cdt.mint(who, 1000 ether);
        vm.startPrank(who);
        cdt.approve(address(game), type(uint256).max);
        cdt.approve(address(breeding), type(uint256).max);
        id = game.createPet(name);
        for (uint256 att; att < 10; att++) {
            for (uint256 b; b < 5; b++) game.trainBatch(id, 0, 20);
            for (uint256 i; i < 14 && game.healthOfToken(id) != 3; i++) game.race(id, 0, uint32(0xACE + att * 131 + i));
            if (game.healthOfToken(id) == 3) break;
            game.clearHead(id);
        }
        vm.stopPrank();
        token.mint(who, 1000);   // BYTES for stakes/fees (starter grant is gone)
        require(game.healthOfToken(id) == 3, "setup: pet never reached HEALTHY");
    }

    /// Retire `who`'s pet by breeding it against a throwaway dam owned by `who`
    /// (self-stud: no fee, no listing). The pet keeps its trained brain.
    function _retire(address who, uint256 pet) internal {
        vm.startPrank(who);
        uint256 dam = game.createPet("throwaway");
        breeding.breed(pet, dam);
        vm.stopPrank();
        require(breeding.retired(pet), "setup: pet not retired");
    }

    /// Movement Q-table hash (the heritable bloodline product).
    function _moveHash(uint256 id) internal view returns (bytes32) {
        (uint32[] memory hs, uint32[] memory q) = engine.getBrain(id);
        return keccak256(abi.encode(hs, q));
    }

    /// Duel (Lane Blotto) policy-table hash — EXCLUDES the win/loss/draw record
    /// (a scoreboard, not the brain), which increments regardless of learning.
    function _blotHash(uint256 id) internal view returns (bytes32) {
        (int8[8][9] memory table,,,) = engine.getBlotBrain(id);
        return keccak256(abi.encode(table));
    }

    /// The whole brain: movement policy + duel policy.
    function _brain(uint256 id) internal view returns (bytes32) {
        return keccak256(abi.encode(_moveHash(id), _blotHash(id)));
    }

    // ----------------------------------------------------- ghost (inert wager)
    /// A retired pet CAN commit+settle the ghost, but stakes NOTHING and earns
    /// NOTHING (BYTES unchanged across the whole cycle) and its brain is frozen.
    function test_retired_ghost_runs_but_is_inert_and_frozen() public {
        uint256 pet = _healthy(alice, "stud");
        _retire(alice, pet);

        uint256 bytesBefore = token.balanceOf(alice);
        bytes32 brainBefore = _brain(pet);

        vm.startPrank(alice);
        for (uint256 i; i < 3; i++) {
            game.challengeGhost(pet, 0, 50);            // stake NOT burned (retired)
            (,, uint64 tb,,,,) = game.ghostCommits(alice);
            vm.roll(uint256(tb) + 1);
            game.settleGhost(alice);                    // no payout (retired)
        }
        vm.stopPrank();

        assertEq(token.balanceOf(alice), bytesBefore, "retired ghost: no stake burned, no payout");
        assertEq(_brain(pet), brainBefore, "retired ghost: brain frozen");
    }

    // ------------------------------------------------- daily (runs, earns zero)
    /// A retired pet runs the FREE daily and FINISHES (healthy brain), yet the
    /// DAILY_REWARD is not minted and the brain stays frozen across many days.
    function test_retired_daily_runs_finishes_but_earns_zero_and_frozen() public {
        uint256 pet = _healthy(alice, "stud");
        _retire(alice, pet);

        uint256 bytesBefore = token.balanceOf(alice);
        bytes32 brainBefore = _brain(pet);

        bool everFinished;
        for (uint256 d; d < 10; d++) {
            vm.prank(alice);
            (bool fin,) = game.runDaily(pet);
            everFinished = everFinished || fin;
            skip(1 days);
        }

        assertTrue(everFinished, "retired pet can still run AND finish the daily");
        assertEq(token.balanceOf(alice), bytesBefore, "retired daily: DAILY_REWARD never minted");
        assertEq(_brain(pet), brainBefore, "retired daily: brain frozen across every run");
    }

    /// The WAGERED daily is barred outright for retired pets.
    function test_retired_wagered_daily_reverts() public {
        uint256 pet = _healthy(alice, "stud");
        _retire(alice, pet);
        vm.prank(alice);
        vm.expectRevert(PocketGP.PetRetired.selector);
        game.runDailyWagered(pet, 10);
    }

    // ------------------------------------------------- workshop (fun, no payout)
    /// A retired pet races a workshop track: it pays the RACE_FEE like anyone
    /// (a cost, not a payout), the AUTHOR still earns their royalty (track
    /// revenue is unaffected by the racer's retirement), and the brain is frozen.
    function test_retired_workshop_runs_author_still_earns_and_frozen() public {
        uint256 pet = _healthy(alice, "stud");
        _retire(alice, pet);

        uint256 racerBefore  = token.balanceOf(alice);
        uint256 authorBefore = token.balanceOf(carol);
        bytes32 brainBefore  = _brain(pet);

        vm.prank(alice);
        shop.race(wsTrack, pet, 12345);

        assertEq(token.balanceOf(alice), racerBefore - shop.RACE_FEE(), "retired racer only pays the fee, earns nothing");
        assertEq(token.balanceOf(carol), authorBefore + shop.AUTHOR_SHARE(), "author royalty is UNAFFECTED by racer retirement");
        assertEq(_brain(pet), brainBefore, "retired workshop: brain frozen");
    }

    // ------------------------------------------- brain-mutating ops all revert
    function test_retired_training_and_clearhead_revert() public {
        uint256 pet = _healthy(alice, "stud");
        _retire(alice, pet);

        vm.startPrank(alice);
        vm.expectRevert(PocketGP.PetRetired.selector);
        game.train(pet, 0);
        vm.expectRevert(PocketGP.PetRetired.selector);
        game.trainBatch(pet, 0, 5);
        vm.expectRevert(PocketGP.PetRetired.selector);
        game.clearHead(pet);
        vm.stopPrank();
    }

    // ---------------------------------------------------- NON-retired controls
    /// Control: a NON-retired pet still EARNS the daily reward and still LEARNS
    /// in the venue (its duel Blotto brain changes over repeated daily runs).
    function test_control_nonretired_earns_and_learns_in_venue() public {
        uint256 pet = _healthy(bob, "racer");   // never bred -> not retired

        // earns: first daily finish mints the reward. The daily seed is now FIXED
        // per day (keccak(day, mazeId) — no per-call reroll), so finishing is a
        // deterministic property of (this pet's brain, that day's maze). The daily
        // maze differs from the tier track, so a tier-trained brain solves only a
        // small fraction of days; scan distinct days until this pet's brain lands
        // one (deterministic, not flaky — foundry has no real randomness).
        uint256 b0 = token.balanceOf(bob);
        bool fin;
        for (uint256 d; d < 120 && !fin; d++) {
            vm.prank(bob);
            (fin,) = game.runDaily(pet);
            if (!fin) skip(1 days);
        }
        assertTrue(fin, "control pet finishes the daily on some day");
        assertGe(token.balanceOf(bob), b0 + game.DAILY_REWARD(), "non-retired pet EARNS the daily reward");

        // learns: the duel brain changes across venue runs (mask OFF for it)
        bytes32 blotBefore = _blotHash(pet);
        for (uint256 d; d < 12; d++) {
            skip(1 days);
            vm.prank(bob);
            game.runDaily(pet);
        }
        assertTrue(_blotHash(pet) != blotBefore, "non-retired pet LEARNS its duel brain in the venue");
    }

    /// Control: a NON-retired pet can train (brain changes) and clearHead works.
    function test_control_nonretired_can_train_and_clearhead() public {
        uint256 pet = _healthy(bob, "racer");
        bytes32 before = _moveHash(pet);
        vm.prank(bob);
        game.train(pet, 0);
        assertTrue(_moveHash(pet) != before, "non-retired training mutates the brain (learns)");
        vm.prank(bob);
        game.clearHead(pet);   // must not revert
        (uint32 seen,,) = engine.brainStats(pet);
        assertEq(seen, 0, "clearHead wiped the non-retired brain");
    }

    // ------------------------------------------------------------- childCount
    function test_childCount_increments_per_breed() public {
        uint256 stud = _healthy(alice, "stud");
        vm.prank(alice);
        breeding.listStud(stud, 0);

        uint256 dam1 = _healthy(bob, "dam1");
        assertEq(breeding.childCount(stud), 0);
        assertEq(breeding.childCount(dam1), 0);

        vm.prank(bob);
        breeding.breed(stud, dam1);
        assertEq(breeding.childCount(stud), 1, "stud gains a child");
        assertEq(breeding.childCount(dam1), 1, "dam gains a child");

        // stud breeds again with a second dam -> its count climbs, dam1 unchanged
        uint256 dam2 = _healthy(carol, "dam2");
        vm.prank(carol);
        cdt.approve(address(breeding), type(uint256).max);
        vm.prank(carol);
        breeding.breed(stud, dam2);
        assertEq(breeding.childCount(stud), 2, "stud's progeny count climbs with each breed");
        assertEq(breeding.childCount(dam1), 1, "dam1 is unaffected by the second breeding");
        assertEq(breeding.childCount(dam2), 1, "dam2 gains its first child");
    }
}
