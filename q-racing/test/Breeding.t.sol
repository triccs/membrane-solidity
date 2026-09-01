// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PocketGP} from "../src/PocketGP.sol";
import {Bytes} from "../src/Bytes.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {PetLens, IPetLens} from "../src/PetLens.sol";
import {Breeding} from "../src/Breeding.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {Standings} from "../src/Standings.sol";
import {Wagers, IGame} from "../src/Wagers.sol";
import {Tournament, IWagers, ITierSource} from "../src/Tournament.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TrackData} from "../script/TrackData.sol";

/// Stage 3: the stud market + retire-to-breed lineage system
/// (docs/BREEDING-DESIGN.md; measured constants from demo/analysis/*.js).
contract BreedingTest is Test {
    TrackManager tm; QRaceEngine engine; PocketGP game; Bytes token; MockCDT cdt;
    Wagers wag; Tournament cup; PetNFT petNFT; PetLens lens; Breeding breeding;

    address alice = address(0xA11CE);
    address bob   = address(0xB0B);
    address rev   = address(0xFEE);   // stands in for the RevenueDistributor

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

        breeding = new Breeding(petNFT, game, engine, token, IERC20(address(cdt)), rev);
        game.setBreeding(address(breeding));
        engine.setCaller(address(breeding), true);
        game.setTokenMinter(address(breeding), true);

        // Starter BYTES are gone (arb-vector ruling); tests fund via the minter
        // path. The stud market burns BYTES from the requester, so replicate the
        // old 60-BYTES hatch grant on every hatch below.
        game.setTokenMinter(address(this), true);

        vm.warp(1_800_000_000);
        vm.roll(1000);
    }

    // ------------------------------------------------------------ helpers
    /// Hatch + train a pet to HEALTHY for `who` (same recipe as Fielding.t.sol:
    /// rookie skill is bimodal; a dud gets clearHead + retry, bounded).
    function _healthy(address who) internal returns (uint256 id) {
        cdt.mint(who, 1000 ether);
        vm.startPrank(who);
        cdt.approve(address(game), type(uint256).max);
        cdt.approve(address(breeding), type(uint256).max);
        id = game.createPet("p");
        for (uint256 att; att < 10; att++) {
            for (uint256 b; b < 5; b++) game.trainBatch(id, 0, 20);
            for (uint256 i; i < 14 && game.healthOfToken(id) != 3; i++) game.race(id, 0, uint32(0xACE + att * 131 + i));
            if (game.healthOfToken(id) == 3) break;
            game.clearHead(id);
        }
        vm.stopPrank();
        token.mint(who, 60);   // replicate the old hatch grant (stud fees burn BYTES)
        require(game.healthOfToken(id) == 3, "setup: pet never reached HEALTHY");
    }

    /// Hatched-but-untrained pet (owner just needs a breedable token).
    function _raw(address who, string memory name) internal returns (uint256 id) {
        cdt.mint(who, 1000 ether);
        vm.startPrank(who);
        cdt.approve(address(game), type(uint256).max);
        cdt.approve(address(breeding), type(uint256).max);
        id = game.createPet(name);
        vm.stopPrank();
        token.mint(who, 60);   // replicate the old hatch grant (stud fees burn BYTES)
    }

    // ------------------------------------------------------------ stud market
    function test_stud_list_delist_and_ownership() public {
        uint256 a = _raw(alice, "stud");
        vm.prank(alice);
        breeding.listStud(a, 25);
        assertTrue(breeding.studListed(a));
        assertEq(breeding.studFee(a), 25);

        // only the owner may list or delist
        vm.prank(bob);
        vm.expectRevert(Breeding.NotYours.selector);
        breeding.listStud(a, 1);
        vm.prank(bob);
        vm.expectRevert(Breeding.NotYours.selector);
        breeding.delistStud(a);

        vm.prank(alice);
        breeding.delistStud(a);
        assertFalse(breeding.studListed(a));
        assertEq(breeding.studFee(a), 0);
    }

    /// The fee split: BYTES stud fee to the STUD OWNER, flat CDT anti-spam fee
    /// to the RevenueDistributor — balance-assert both sides.
    function test_breed_fee_split() public {
        uint256 stud = _raw(alice, "stud");
        uint256 dam  = _raw(bob, "dam");
        vm.prank(alice);
        breeding.listStud(stud, 25);

        uint256 aliceBytes = token.balanceOf(alice);
        uint256 bobBytes   = token.balanceOf(bob);
        uint256 revCdt     = cdt.balanceOf(rev);
        uint256 bobCdt     = cdt.balanceOf(bob);

        vm.prank(bob);
        uint256 child = breeding.breed(stud, dam);

        assertEq(token.balanceOf(alice), aliceBytes + 25, "stud owner earns the BYTES fee");
        assertEq(token.balanceOf(bob), bobBytes - 25, "requester pays the BYTES fee");
        assertEq(cdt.balanceOf(rev), revCdt + breeding.BREED_CDT_FEE(), "CDT fee routed to the revDistributor");
        assertEq(cdt.balanceOf(bob), bobCdt - breeding.BREED_CDT_FEE(), "requester pays the CDT fee");
        assertEq(petNFT.ownerOf(child), bob, "child minted to the requester");
    }

    // ------------------------------------------------------------ inheritance
    /// The young-brain discount: the child gets a REAL brain (some rows) but a
    /// THINNED one (~40% of the union — measurably fewer states than a full-
    /// inheritance child would carry). Trained parents overlap heavily on the
    /// shared rookie track, so union ~= the larger parent.
    function test_breed_child_has_partial_inheritance() public {
        uint256 stud = _healthy(alice);
        uint256 dam  = _healthy(bob);
        (uint32 sA,,) = engine.brainStats(stud);
        (uint32 sB,,) = engine.brainStats(dam);
        assertGt(sA, 5); assertGt(sB, 5);

        vm.prank(alice);
        breeding.listStud(stud, 0);
        vm.prank(bob);
        uint256 child = breeding.breed(stud, dam);

        (uint32 sC,,) = engine.brainStats(child);
        uint32 larger = sA > sB ? sA : sB;
        assertGt(sC, 0, "child inherits SOMETHING");
        assertLt(sC, larger, "child inherits strictly less than the parents' union (40% discount)");
    }

    // ------------------------------------------------------------ retirement
    /// First breeding retires both parents from every racing entry — league,
    /// wagers, tournaments — while scouting/viewing stays open.
    function test_parents_retired_from_racing() public {
        uint256 stud = _healthy(alice);
        uint256 dam  = _healthy(bob);
        // both raced fine before breeding (HEALTHY == 3, gates passed in setup)
        vm.prank(alice);
        breeding.listStud(stud, 0);
        vm.prank(bob);
        breeding.breed(stud, dam);

        assertTrue(breeding.retired(stud));
        assertTrue(breeding.retired(dam));
        assertEq(game.healthOfToken(stud), 4, "RETIRED grade");
        assertEq(game.healthOfToken(dam), 4, "RETIRED grade");

        // league race: blocked (token-keyed: race the retired stud's tokenId
        // directly — no active-pet switch exists anymore)
        vm.startPrank(alice);
        vm.expectRevert(PocketGP.TierLocked.selector);
        game.race(stud, 0, 1234);
        vm.stopPrank();

        // wager entry: blocked (health gate wants exactly HEALTHY)
        vm.prank(alice);
        vm.expectRevert(Wagers.NotRaceReady.selector);
        wag.openChallengeFor(0, 5, stud);

        // tournament registration: blocked
        cup.create(0, 0);
        vm.prank(alice);
        vm.expectRevert(Tournament.NotRaceReady.selector);
        cup.registerForToken(stud);

        // scouting/viewing stays open: the brain remains and consent holds
        assertTrue(lens.scoutableToken(stud), "retired pets can still be scouted/viewed");
        (uint32 s,,) = engine.brainStats(stud);
        assertGt(s, 0, "the brain remains");
    }

    /// Parents breed FOREVER (PFL pattern): second breeding works, and the
    /// stud is not retired twice (exactly one Retired event across two breeds).
    function test_parents_can_breed_again_no_double_retire() public {
        uint256 stud = _raw(alice, "stud");
        uint256 dam1 = _raw(bob, "dam1");
        vm.prank(alice);
        breeding.listStud(stud, 5);

        vm.recordLogs();
        vm.prank(bob);
        uint256 c1 = breeding.breed(stud, dam1);

        // second dam, same stud
        vm.prank(bob);
        uint256 dam2 = game.createPet("dam2");
        vm.prank(bob);
        uint256 c2 = breeding.breed(stud, dam2);
        assertGt(c2, c1, "second child minted");

        // exactly ONE Retired(stud) across both breeds
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = keccak256("Retired(uint256)");
        uint256 studRetires;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == sig && uint256(logs[i].topics[1]) == stud) studRetires++;
        }
        assertEq(studRetires, 1, "no double-retire");
        assertTrue(breeding.retired(stud));
    }

    // ------------------------------------------------------------ cooled schedule
    /// A bred child trains from the cooled epsilon (20%), never the fresh 90%
    /// ramp — the measured guard against corrupting the inherited brain. After
    /// clearHead (brain wiped) the child returns to the fresh ramp: there is
    /// no inherited brain left to protect.
    function test_bred_child_trains_on_cooled_schedule() public {
        uint256 stud = _raw(alice, "stud");
        uint256 dam  = _raw(bob, "dam");
        vm.prank(alice);
        breeding.listStud(stud, 0);
        vm.prank(bob);
        uint256 child = breeding.breed(stud, dam);

        // the newborn is a fresh pet token owned by bob (token-keyed: no
        // active-pet concept anymore — use the returned child tokenId)
        PetLens.Card memory card = lens.getPetCard(child);
        assertEq(card.trainRaces, 0);
        assertEq(card.trainEpsPct, 20, "bred pet starts COOLED, not at the 90% ramp");

        // stays cooled as training accrues
        vm.startPrank(bob);
        game.trainBatch(child, 0, 10);
        card = lens.getPetCard(child);
        assertEq(card.trainEpsPct, 20, "cooled schedule is flat");

        // wipe -> fresh ramp again (nothing inherited left to protect)
        game.clearHead(child);
        card = lens.getPetCard(child);
        assertEq(card.trainEpsPct, 90, "clearHead returns the pet to the fresh ramp");
        vm.stopPrank();
    }

    // ------------------------------------------------------------ lineage
    function test_generation_increments_across_two_generations() public {
        uint256 a = _raw(alice, "A");
        uint256 b = _raw(alice, "B");   // alice owns both -> self-stud, no listing
        vm.prank(alice);
        uint256 c1 = breeding.breed(a, b);
        (uint256 st, uint256 dm, uint32 gen) = breeding.lineage(c1);
        assertEq(st, a); assertEq(dm, b); assertEq(gen, 1, "founders are gen 0");

        // gen-2: child x founder -> max(1, 0) + 1 = 2
        vm.prank(alice);
        uint256 c2 = breeding.breed(c1, a);
        (,, uint32 gen2) = breeding.lineage(c2);
        assertEq(gen2, 2, "generation = max(parents') + 1");
    }

    // ------------------------------------------------------------ edges
    /// Self-stud: both tokens owned by the caller — allowed with NO fee and no
    /// listing required.
    function test_self_stud_no_fee_no_listing() public {
        uint256 a = _raw(alice, "A");
        uint256 b = _raw(alice, "B");
        uint256 bytesBefore = token.balanceOf(alice);
        vm.prank(alice);
        uint256 child = breeding.breed(a, b);
        assertEq(petNFT.ownerOf(child), alice);
        assertEq(token.balanceOf(alice), bytesBefore, "no BYTES moved on a self-stud breed");
    }

    function test_unlisted_foreign_stud_reverts() public {
        uint256 stud = _raw(alice, "stud");
        uint256 dam  = _raw(bob, "dam");
        vm.prank(bob);
        vm.expectRevert(Breeding.NotListed.selector);
        breeding.breed(stud, dam);
    }

    function test_breed_requires_dam_ownership_and_distinct_tokens() public {
        uint256 stud = _raw(alice, "stud");
        uint256 dam  = _raw(bob, "dam");
        vm.prank(alice);
        breeding.listStud(stud, 0);
        // alice does not own bob's dam
        vm.prank(alice);
        vm.expectRevert(Breeding.NotYours.selector);
        breeding.breed(stud, dam);
        // a token cannot breed with itself
        vm.prank(bob);
        vm.expectRevert(Breeding.SameToken.selector);
        breeding.breed(dam, dam);
    }

    function test_cdt_allowance_required() public {
        uint256 stud = _raw(alice, "stud");
        uint256 dam  = _raw(bob, "dam");
        vm.prank(alice);
        breeding.listStud(stud, 0);
        vm.prank(bob);
        cdt.approve(address(breeding), 0);   // revoke the helper's approval
        vm.prank(bob);
        vm.expectRevert(Bytes.InsufficientAllowance.selector);
        breeding.breed(stud, dam);
    }
}
