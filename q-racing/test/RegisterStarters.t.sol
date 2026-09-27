// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// REGISTER-STARTERS REGRESSION TEST — DEFAULT profile (fast, no research sim).
//
// Exercises the exact same script/StarterImport.sol#importLine() core that
// script/RegisterStarters.s.sol calls (the genesis ceremony: import trained
// starter-star brains on-chain + register them as starter lines), against a
// fresh TrackManager + QRaceEngine + PetNFT + Genesis stack, using an
// in-memory 2-of-3-line fixture in place of script/data/genesis-stars.json
// (the "balanced" third line does not exist yet — this is exactly the
// partial-corpus shape the script must also handle gracefully).
//
// Asserts: brainKind is set per imported line, getNNBrain's words round-trip
// EXACTLY against the fixture, Genesis.starterLines()/linesSet() reflect
// only the imported slots (the un-imported "balanced" slot 2 stays unset),
// and mintStarter() then works end-to-end (CDT approve + mint, the minted
// pet's bud brain exists and inherits the line's kind).

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {Genesis} from "../src/Genesis.sol";
import {PocketGP} from "../src/PocketGP.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {QBrainLib} from "../src/QBrainLib.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {StarterImport} from "../script/StarterImport.sol";

contract RegisterStartersTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    PetNFT petNFT;
    PocketGP game;
    Genesis genesis;
    MockCDT cdt;
    address constant REV = address(0xD15); // revenue distributor sink

    // Same default base RegisterStarters.s.sol uses, so carIds here match
    // what the real script would derive for slots 0 (ladder) / 1 (ring).
    uint256 constant STARTER_CAR_BASE = 0x57A00000;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        cdt = new MockCDT();
        // Genesis hatches through PocketGP.initBredPet (one citizenship, owner
        // ruling 2026-09-27): PocketGP is the PetNFT root and names Genesis.
        game = new PocketGP(engine, tm, IERC20(address(cdt)));
        petNFT = new PetNFT(address(game));
        game.setPetNFT(petNFT);
        genesis = new Genesis(engine, game, IERC20(address(cdt)), REV);
        game.setGenesis(address(genesis));

        // Auth: the test contract deployed both QRaceEngine and Genesis, so
        // it is already engine.owner() and genesis.owner() — exactly the
        // single-broadcaster-key precondition RegisterStarters.s.sol
        // documents. It grants itself engine-caller rights the same way the
        // script grants the broadcaster caller rights on itself (needed for
        // the direct setBrainKind/setNNBrainWeights import calls below), AND
        // grants Genesis engine-caller rights (needed for mintStarter's own
        // internal setBrainKind/breedBrains calls — see Genesis.sol's AUTH
        // note and Deploy.s.sol's identical wiring).
        engine.setCaller(address(this), true);
        engine.setCaller(address(genesis), true);

        // The buyer (this contract) is funded + approved for the 3-CDT fee,
        // for the end-to-end mintStarter check below.
        cdt.mint(address(this), 1000e18);
        cdt.approve(address(genesis), type(uint256).max);
    }

    function _line(uint8 kind, uint256[] memory words) internal pure returns (StarterImport.Line memory) {
        return StarterImport.Line({present: true, kind: kind, words: words});
    }

    /// Deterministic pseudo-trained-shaped weights — not real brain training
    /// output, just distinct-per-line fill so the round-trip assertion is
    /// meaningful (real genesis-stars.json words are also arbitrary uint256s
    /// from the engine's PoV; QRaceEngine.setNNBrainWeights only checks
    /// length, never content).
    function _words(uint256 n, uint256 salt) internal pure returns (uint256[] memory w) {
        w = new uint256[](n);
        for (uint256 i; i < n; i++) {
            w[i] = uint256(keccak256(abi.encodePacked("fixture", salt, i)));
        }
    }

    // ---- core import: round-trip + partial-corpus (2-of-3) handling --------

    function test_importLine_roundTripsWeights_andRegistersSlot() public {
        // Tiny 2-line fixture mirroring genesis-stars.json's CURRENT shape
        // (ladder + ring authored, "balanced" not yet added): both kind 2
        // (MLP, matching the real corpus's 78-word kind), distinct words.
        uint256 nWords = QBrainLib.MLP_WORDS;
        uint256[] memory wLadder = _words(nWords, 0x1ADD0);
        uint256[] memory wRing = _words(nWords, 0x21120);

        uint256 carLadder = STARTER_CAR_BASE + 0 + 1; // slot 0
        uint256 carRing = STARTER_CAR_BASE + 1 + 1; // slot 1

        StarterImport.importLine(engine, genesis, 0, carLadder, _line(2, wLadder), 0x1111);
        StarterImport.importLine(engine, genesis, 1, carRing, _line(2, wRing), 0x2222);

        // brainKind set per imported line
        assertEq(engine.brainKind(carLadder), 2, "ladder brainKind");
        assertEq(engine.brainKind(carRing), 2, "ring brainKind");

        // getNNBrain words round-trip EXACTLY
        (uint8 kL, uint256[] memory gotL) = engine.getNNBrain(carLadder);
        assertEq(kL, 2, "ladder kind readback");
        assertEq(gotL.length, wLadder.length, "ladder words length");
        for (uint256 i; i < wLadder.length; i++) {
            assertEq(gotL[i], wLadder[i], "ladder word mismatch");
        }

        (uint8 kR, uint256[] memory gotR) = engine.getNNBrain(carRing);
        assertEq(kR, 2, "ring kind readback");
        assertEq(gotR.length, wRing.length, "ring words length");
        for (uint256 i; i < wRing.length; i++) {
            assertEq(gotR[i], wRing[i], "ring word mismatch");
        }

        // starterLines() returns the imported carIds; slot 2 ("balanced")
        // was never imported and stays unset.
        uint256[3] memory lines = genesis.starterLines();
        assertEq(lines[0], carLadder, "slot0 carId");
        assertEq(lines[1], carRing, "slot1 carId");
        assertEq(lines[2], 0, "slot2 (balanced) never registered");
        assertEq(genesis.linesSet(), 2, "only 2 of 3 lines registered, graceful partial corpus");

        // mintStarter then works end-to-end for a registered line: CDT
        // approve (done in setUp) + mint, bud brain exists.
        assertEq(cdt.balanceOf(REV), 0);
        uint256 id = genesis.mintStarter(0); // ladder line
        assertEq(petNFT.ownerOf(id), address(this), "starter minted to caller");
        assertEq(cdt.balanceOf(REV), genesis.MINT_FEE(), "3 CDT collected");
        assertEq(engine.brainKind(id), 2, "bud inherits ladder's kind");
        (, uint256[] memory budWords) = engine.getNNBrain(id);
        assertGt(budWords.length, 0, "bud brain exists");
    }

    // ---- mintStarter reverts for the never-imported slot --------------------

    function test_missingLine_notMintable() public {
        // "balanced" (slot 2) was never imported in this fixture — mirrors
        // the script skipping an absent JSON entry entirely.
        assertEq(genesis.linesSet(), 0, "nothing imported yet in this test");
        vm.expectRevert(Genesis.LineNotSet.selector);
        genesis.mintStarter(2);
    }

    // ---- carId derivation sanity: distinct, clear of other id families -----

    function test_starterCarIds_distinct_andClearOfOtherFamilies() public pure {
        uint256 car0 = STARTER_CAR_BASE + 0 + 1;
        uint256 car1 = STARTER_CAR_BASE + 1 + 1;
        uint256 car2 = STARTER_CAR_BASE + 2 + 1;
        assertTrue(car0 != car1 && car1 != car2 && car0 != car2, "distinct per slot");

        // clear of GhostPack's GHOST_BASE family: the legacy singleton
        // 0x6057 and its three derived members (GHOST_BASE<<16)|1..3
        // (GhostPack.sol:38,73-75) — no numeric overlap with any starter id.
        uint256 ghostBase = 0x6057;
        uint256[3] memory ghostMembers = [ghostBase << 16 | 1, ghostBase << 16 | 2, ghostBase << 16 | 3];
        uint256[3] memory cars = [car0, car1, car2];
        for (uint256 i; i < 3; i++) {
            assertTrue(cars[i] != ghostBase, "clear of legacy GHOST_ID");
            for (uint256 j; j < 3; j++) {
                assertTrue(cars[i] != ghostMembers[j], "clear of derived GHOST_BASE member");
            }
        }

        // clear of small sequential PetNFT ids (PetNFT.mint hands out 1, 2,
        // 3, ... — starter ids sit ~1.47B above that band).
        assertTrue(car0 > 1_000_000 && car1 > 1_000_000 && car2 > 1_000_000, "clear of small sequential PetNFT ids");
    }
}
