// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// WAGER-ESCROW FIELDING — exploit regressions for the 2026-10-02 audit's
// item 1 (research/design-vs-implementation.md): "WagerEscrow lets anyone
// field any carId" (no ownership, consent, health or retirement check).
//
// Every test runs on the REAL stack (script/DeployStack.sol, the routine both
// deploy scripts run) with the three certified NN founder lines imported from
// script/data/genesis-stars.json (the RegisterStarters ceremony). Players own
// NN Genesis starter pets and NN WorldCampaign buds rooted from them — the real
// product path.
//
// The `test_exploit_*` tests are written against the escrow's UNCHANGED
// selectors and plain error signatures, so this file also compiles against
// the pre-fix code: there every exploit test FAILS (the foreign brain is
// accepted, nothing reverts); on the fixed code every one PASSES (the
// FieldGate refuses it). Both runs are recorded in
// research/design-vs-implementation.md (audit-fixes lane, 2026-10-03).

import {Test} from "forge-std/Test.sol";
import {StackHarness} from "./StackHarness.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PocketGP} from "../src/PocketGP.sol";
import {Bytes} from "../src/Bytes.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {WorldCampaign} from "../src/WorldCampaign.sol";
import {CommunityCampaign} from "../src/CommunityCampaign.sol";
import {WorldRegistry} from "../src/WorldRegistry.sol";
import {Workshop} from "../src/Workshop.sol";
import {WagerEscrow} from "../src/WagerEscrow.sol";
import {Breeding} from "../src/Breeding.sol";
import {Genesis} from "../src/Genesis.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {TrackData} from "../script/TrackData.sol";

contract WagerEscrowFieldingTest is Test {
    StackHarness h;
    QRaceEngine engine;
    PocketGP game;
    Bytes token;
    PetNFT petNFT;
    WorldCampaign wc;
    CommunityCampaign cc;
    WagerEscrow escrow;
    Breeding breeding;
    Genesis genesis;
    MockUSDC usdc;
    uint32 w1;

    address alice = address(0xA11CE);  // the attacker
    address bob = address(0xB0B);      // the victim / an honest owner

    uint256 constant LADDER = 0x57A00001; // Genesis founder lines (unowned brains)
    uint256 constant RING = 0x57A00002;
    uint256 constant GHOST_BASE = 0x6057; // GhostPack member 0
    uint256 constant DAILY_GHOST = 0x6D6C0001; // RegisterGhosts' W1 daily ghost id

    // FieldGate ref layout (src/FieldGate.sol), computed locally so this file
    // compiles against the pre-fix escrow too
    function _budRef(uint32 worldId, uint8 slot) internal pure returns (uint256) {
        return (uint256(1) << 248) | (uint256(worldId) << 8) | slot;
    }

    function _ccRef(uint32 worldId, uint8 slot) internal pure returns (uint256) {
        return (uint256(2) << 248) | (uint256(worldId) << 8) | slot;
    }

    function setUp() public {
        vm.warp(1_800_000_000);
        vm.roll(1000);
        h = new StackHarness();
        h.deploy();
        h.importStarters(vm.readFile("script/data/genesis-stars.json"));
        w1 = h.registerPlainWorld();
        h.grantBytesMinter(address(this));
        engine = h.c_engine();
        game = h.c_game();
        token = h.c_token();
        petNFT = h.c_petNFT();
        wc = h.c_wc();
        cc = h.c_cc();
        escrow = h.c_escrow();
        breeding = h.c_breeding();
        genesis = h.c_genesis();
        usdc = h.c_usdc();
        (C.trackId,,,,) = game.getTier(0);
        C.duelGame = 1;
        address[2] memory ps = [alice, bob];
        for (uint256 i; i < 2; i++) {
            usdc.mint(ps[i], 1_000e6);
            token.mint(ps[i], 1_000);
            vm.startPrank(ps[i]);
            usdc.approve(address(genesis), type(uint256).max);
            usdc.approve(address(wc), type(uint256).max);
            usdc.approve(address(game), type(uint256).max);
            usdc.approve(address(breeding), type(uint256).max);
            vm.stopPrank();
        }
    }

    // ---------------------------------------------------------------- helpers
    function _starter(address who, uint8 line) internal returns (uint256 pet) {
        vm.prank(who);
        pet = genesis.mintStarter(line);
    }

    /// who's NN W1 bud in `slot`, rooted from a fresh Genesis starter of `line`
    function _bud(address who, uint8 line, uint8 slot) internal returns (uint256 car) {
        uint256 pet = _starter(who, line);
        vm.prank(who);
        wc.budFromPet(w1, slot, pet, uint32(0xB0D + slot));
        car = wc.budCarId(who, w1, slot);
    }

    /// Content is built ONCE in setUp: an external view inside a pranked
    /// call's arguments would consume the prank.
    WagerEscrow.Content internal C;

    function _content() internal view returns (WagerEscrow.Content memory) {
        return C;
    }

    function _brainHash(uint256 carId) internal view returns (bytes32) {
        (uint32[] memory hs, uint32[] memory q) = engine.getBrain(carId);
        (uint8 kind, uint256[] memory words) = engine.getNNBrain(carId);
        return keccak256(abi.encode(hs, q, kind, words));
    }

    /// A HEALTHY hatched (tabular) pet: the Wagers/Fielding suites' recipe
    /// (train, race the league until the finish badge reads HEALTHY).
    function _healthyPet(address who) internal returns (uint256 id) {
        vm.startPrank(who);
        id = game.createPet("h");
        for (uint256 att; att < 10; att++) {
            for (uint256 b; b < 5; b++) game.trainBatch(id, 0, 20);
            for (uint256 i; i < 14 && game.healthOfToken(id) != 3; i++) game.race(id, 0, uint32(0xACE + att * 131 + i));
            if (game.healthOfToken(id) == 3) break;
            game.clearHead(id);
        }
        vm.stopPrank();
        require(game.healthOfToken(id) == 3, "setup: pet never reached HEALTHY");
    }

    function _err(string memory sig) internal pure returns (bytes memory) {
        return abi.encodeWithSignature(sig);
    }

    // ======================================================= exploit regressions
    /// A Genesis founder line is an UNOWNED certified brain (owner ruling
    /// 2026-09-27). Before the fix anyone could clone it into a pot.
    function test_exploit_founder_line_refused() public {
        assertEq(engine.brainKind(LADDER), 2, "the founder is the imported NN line");
        vm.prank(alice);
        vm.expectRevert(_err("NotYours()"));
        escrow.propose(_content(), 10, address(0), LADDER, keccak256("a"));

        uint256 tid = escrow.createTournament(_content(), 10, 4);
        vm.prank(alice);
        vm.expectRevert(_err("NotYours()"));
        escrow.enterTournament(tid, RING, keccak256("a"));
    }

    /// Another player's certified-stock bud: its carId is public. Before the
    /// fix alice could field bob's bud as her own.
    function test_exploit_other_players_bud_refused() public {
        uint256 bobBud = _bud(bob, 0, 0);
        assertGe(engine.brainKind(bobBud), 2, "an NN bud");
        // the raw carId (what the old escrow took)
        vm.prank(alice);
        vm.expectRevert(_err("BadRef()"));
        escrow.propose(_content(), 10, address(0), bobBud, keccak256("a"));
        // naming bob's slot resolves against the CALLER: alice has no bud there
        vm.prank(alice);
        vm.expectRevert(_err("NoBud()"));
        escrow.propose(_content(), 10, address(0), _budRef(w1, 0), keccak256("a"));
    }

    /// Another player's PetNFT pet (bob's Genesis starter; scoutable by
    /// default). Fielding someone else's pet with consent is a Wagers /
    /// Tournament feature (70/30 split); the escrow has no split, so it is
    /// owner-only.
    function test_exploit_other_players_pet_refused() public {
        uint256 bobPet = _starter(bob, 1);
        vm.prank(alice);
        vm.expectRevert(_err("NotYours()"));
        escrow.propose(_content(), 10, address(0), bobPet, keccak256("a"));

        uint256 tid = escrow.createTournament(_content(), 10, 4);
        vm.prank(alice);
        vm.expectRevert(_err("NotYours()"));
        escrow.enterTournament(tid, bobPet, keccak256("a"));
    }

    /// PLAYABLE-BUT-INERT (docs/BREEDING-DESIGN.md:93-95): a retired stud is
    /// barred from wagers and tournaments. The owner's HEALTHY pet fields fine
    /// (positive control); once it breeds it is RETIRED and refused.
    function test_exploit_retired_stud_refused() public {
        uint256 stud = _healthyPet(bob);
        vm.prank(bob);
        uint256 dam = game.createPet("d");

        vm.prank(bob);
        uint256 id = escrow.propose(_content(), 10, address(0), stud, keccak256("ok"));
        vm.prank(bob);
        escrow.cancel(id);

        vm.prank(bob);
        breeding.breed(stud, dam);
        assertTrue(breeding.retired(stud), "bred => retired");
        assertEq(game.healthOfToken(stud), 4, "RETIRED grade");

        vm.prank(bob);
        vm.expectRevert(_err("NotRaceReady()"));
        escrow.propose(_content(), 10, address(0), stud, keccak256("r"));

        uint256 tid = escrow.createTournament(_content(), 10, 4);
        vm.prank(bob);
        vm.expectRevert(_err("NotRaceReady()"));
        escrow.enterTournament(tid, stud, keccak256("r"));
    }

    /// The owner's own pet that has not proven it finishes (UNRATED: a fresh
    /// Genesis starter) is refused — the same HEALTHY gate Wagers/Tournament
    /// apply.
    function test_exploit_unhealthy_own_pet_refused() public {
        uint256 pet = _starter(alice, 0);
        assertEq(game.healthOfToken(pet), 0, "UNRATED");
        vm.prank(alice);
        vm.expectRevert(_err("NotRaceReady()"));
        escrow.propose(_content(), 10, address(0), pet, keccak256("a"));
    }

    /// GhostPack bosses, daily ghosts, and the escrow's own frozen clones are
    /// nobody's pets.
    function test_exploit_ghosts_and_clones_refused() public {
        uint256[3] memory foreign = [GHOST_BASE, DAILY_GHOST, escrow.frozenCarId(0, 0)];
        for (uint256 i; i < foreign.length; i++) {
            vm.prank(alice);
            vm.expectRevert();
            escrow.propose(_content(), 10, address(0), foreign[i], keccak256(abi.encodePacked(i)));
        }
    }

    /// accept() is gated too: bob proposes honestly, alice may not answer with
    /// a founder line or bob's own bud.
    function test_exploit_accept_with_foreign_brain_refused() public {
        _bud(bob, 0, 0);
        vm.prank(bob);
        uint256 id = escrow.propose(_content(), 10, address(0), _budRef(w1, 0), keccak256("b"));
        vm.prank(alice);
        vm.expectRevert(_err("NotYours()"));
        escrow.accept(id, LADDER, keccak256("a"));
        uint256 bobBud = wc.budCarId(bob, w1, 0);
        vm.prank(alice);
        vm.expectRevert(_err("BadRef()"));
        escrow.accept(id, bobBud, keccak256("a"));
    }

    // ============================================================ the rule works
    /// Owners field their OWN NN buds end to end: the stored car is the
    /// caller's bud, the frozen clones are byte-exact copies, and the wager
    /// settles.
    function test_owner_fields_own_buds_end_to_end() public {
        uint256 aBud = _bud(alice, 0, 0);
        uint256 bBud = _bud(bob, 1, 0);
        bytes32 sa = keccak256("sa");
        bytes32 sb = keccak256("sb");
        vm.prank(alice);
        uint256 id = escrow.propose(_content(), 50, bob, _budRef(w1, 0), keccak256(abi.encodePacked(sa)));
        vm.prank(bob);
        escrow.accept(id, _budRef(w1, 0), keccak256(abi.encodePacked(sb)));
        (uint256 carA, uint256 carB, uint256 fA, uint256 fB) = escrow.getWagerCars(id);
        assertEq(carA, aBud, "the proposer's ref resolved to HER bud");
        assertEq(carB, bBud, "the acceptor's ref resolved to HIS bud");
        assertEq(_brainHash(fA), _brainHash(aBud), "frozen A = exact copy");
        assertEq(_brainHash(fB), _brainHash(bBud), "frozen B = exact copy");
        (,,,,,,, uint64 tb,,) = escrow.getWager(id);
        vm.prank(alice);
        escrow.reveal(id, sa);
        vm.prank(bob);
        escrow.reveal(id, sb);
        vm.roll(uint256(tb) + 1);
        escrow.settle(id);
        (,,,, WagerEscrow.Status st,,,,,) = escrow.getWager(id);
        assertEq(uint8(st), uint8(WagerEscrow.Status.Settled));
        assertEq(token.balanceOf(alice) + token.balanceOf(bob), 2_000, "pot conserved (creatorless content)");
    }

    /// The proposer is FROZEN AT PROPOSE: a rebirth of the source slot between
    /// propose and accept cannot reach the pot.
    function test_proposer_frozen_at_propose() public {
        uint256 aBud = _bud(alice, 0, 0);
        bytes32 before = _brainHash(aBud);
        vm.prank(alice);
        uint256 id = escrow.propose(_content(), 10, address(0), _budRef(w1, 0), keccak256("a"));
        // alice re-buds the slot from a different line: the source brain changes
        uint256 other = _starter(alice, 2);
        vm.prank(alice);
        wc.budFromPet(w1, 0, other, 0x777);
        assertTrue(_brainHash(aBud) != before, "the source slot was reborn");
        _bud(bob, 1, 0);
        vm.prank(bob);
        escrow.accept(id, _budRef(w1, 0), keccak256("b"));
        (,, uint256 fA,) = escrow.getWagerCars(id);
        assertEq(_brainHash(fA), before, "the pot races the brain fielded at propose");
    }

    /// Owners enter brackets with their own buds; a founder line is refused at
    /// the door; the bracket settles on the owners' brains.
    function test_tournament_owner_buds_only() public {
        uint256 aBud = _bud(alice, 0, 0);
        uint256 bBud = _bud(bob, 2, 0);
        uint256 tid = escrow.createTournament(_content(), 10, 2);
        vm.prank(alice);
        escrow.enterTournament(tid, _budRef(w1, 0), keccak256("a"));
        vm.prank(bob);
        escrow.enterTournament(tid, _budRef(w1, 0), keccak256("b"));
        (, uint256 car0, uint256 f0) = escrow.getTourEntrant(tid, 0);
        (, uint256 car1, uint256 f1) = escrow.getTourEntrant(tid, 1);
        assertEq(car0, aBud);
        assertEq(car1, bBud);
        assertEq(_brainHash(f0), _brainHash(aBud));
        assertEq(_brainHash(f1), _brainHash(bBud));
        escrow.startTournament(tid);
        (,,,,, uint64 tb,,) = escrow.getTournament(tid);
        vm.roll(uint256(tb) + 1);
        escrow.settleMatch(tid, 0);
        (,,,, WagerEscrow.Status st,,,) = escrow.getTournament(tid);
        assertEq(uint8(st), uint8(WagerEscrow.Status.Settled));
    }

    /// CommunityCampaign buds: the owner fields theirs by (world, slot); the
    /// raw carId is refused for anyone.
    function test_community_bud_owner_only() public {
        Workshop shop = h.c_shop();
        WorldRegistry reg = h.c_reg();
        (uint8 w, uint8 hh, bytes memory tiles) = TrackData.QMGOO();
        vm.prank(bob);
        uint256 idx = shop.publish(w, hh, tiles, bytes32("r"));
        (Workshop.Entry memory e,) = shop.get(idx);
        tiles[20] = 0x10; // a distinct-content trial (CommunityCampaign.t.sol's flip)
        vm.prank(bob);
        uint256 idx2 = shop.publish(w, hh, tiles, bytes32("t"));
        (Workshop.Entry memory e2,) = shop.get(idx2);
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = e.trackId;
        vm.prank(bob);
        uint32 cw = reg.registerWorld(rungs, e2.trackId, 400, 100, 60, "Bob World");
        uint256 pet = _starter(bob, 0);
        vm.prank(bob);
        cc.budFromPet(cw, 0, pet, 0x5EED);
        uint256 ccBud = cc.budCarId(bob, cw, 0);

        uint256 tid = escrow.createTournament(_content(), 10, 4);
        vm.prank(alice);
        vm.expectRevert(_err("BadRef()"));
        escrow.enterTournament(tid, ccBud, keccak256("a"));
        vm.prank(alice);
        vm.expectRevert(_err("NoBud()"));
        escrow.enterTournament(tid, _ccRef(cw, 0), keccak256("a"));
        vm.prank(bob);
        escrow.enterTournament(tid, _ccRef(cw, 0), keccak256("b"));
        (, uint256 car,) = escrow.getTourEntrant(tid, 0);
        assertEq(car, ccBud, "bob's community bud");
    }
}
