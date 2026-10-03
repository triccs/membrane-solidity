// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// NN BREEDING (audit item 7, research/nn-breeding.md): Breeding.breed on two
// NN Genesis starters makes an NN foal of the parents' kind. Runs on the REAL
// stack (DeployStack + the RegisterStarters ceremony over
// script/data/genesis-stars.json): starters minted through Genesis (3 USDC),
// the foal through Breeding (2 USDC, both parents retire), the foal budded into
// a campaign world through WorldCampaign. The foal's weight words are pinned to
// the byte-exact twin (scripts/nn-foal-fixture.js, demo/engine.js ENGINE.chain).

import {Test} from "forge-std/Test.sol";
import {StackHarness} from "./StackHarness.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PocketGP} from "../src/PocketGP.sol";
import {Bytes} from "../src/Bytes.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {WorldCampaign} from "../src/WorldCampaign.sol";
import {Breeding} from "../src/Breeding.sol";
import {Genesis} from "../src/Genesis.sol";
import {MockUSDC} from "../src/MockUSDC.sol";

contract BreedingNNTest is Test {
    StackHarness h;
    QRaceEngine engine;
    PocketGP game;
    Bytes token;
    PetNFT petNFT;
    WorldCampaign wc;
    Breeding breeding;
    Genesis genesis;
    MockUSDC usdc;
    address treasury;
    uint32 w1;

    address constant BOB = address(0xB0B);
    address constant ALICE = address(0xA11CE);
    /// the pinned blockhash(n - 1) the breed seed folds (scripts/nn-foal-fixture.js)
    bytes32 constant PARENT_HASH = 0xabababababababababababababababababababababababababababababababab;
    /// twin foal words hashes (node scripts/nn-foal-fixture.js)
    bytes32 constant FOAL_LADDER_X_LADDER = 0xca0753693b128da4bb6326a4fa1e370dbf5b751b9126c8a018eac812f0a8b5b3;
    bytes32 constant FOAL_LADDER_X_RING = 0x3789193192315b8b88911294a56add27c464d330e62fe497d636ce394da01b95;

    function setUp() public {
        vm.warp(1_800_000_000);
        vm.roll(1000);
        h = new StackHarness();
        h.deploy();
        h.importStarters(vm.readFile("script/data/genesis-stars.json"));
        w1 = h.registerPlainWorld();
        engine = h.c_engine();
        game = h.c_game();
        token = h.c_token();
        petNFT = h.c_petNFT();
        wc = h.c_wc();
        breeding = h.c_breeding();
        genesis = h.c_genesis();
        usdc = h.c_usdc();
        treasury = genesis.treasury();
        address[2] memory ps = [BOB, ALICE];
        for (uint256 i; i < 2; i++) {
            usdc.mint(ps[i], 100e6);
            vm.startPrank(ps[i]);
            usdc.approve(address(genesis), type(uint256).max);
            usdc.approve(address(breeding), type(uint256).max);
            usdc.approve(address(wc), type(uint256).max);
            usdc.approve(address(game), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _starter(address who, uint8 line) internal returns (uint256 id) {
        vm.prank(who);
        id = genesis.mintStarter(line);
    }

    function _breed(address who, uint256 stud, uint256 dam) internal returns (uint256 child) {
        vm.setBlockhash(block.number - 1, PARENT_HASH);
        vm.prank(who);
        child = breeding.breed(stud, dam);
    }

    function _wordsHash(uint256 id) internal view returns (bytes32) {
        (, uint256[] memory w) = engine.getNNBrain(id);
        return keccak256(abi.encode(w));
    }

    /// Two NN starters of ONE line -> an NN foal (kind 2), byte-exact to the
    /// twin; 2 USDC to the Treasury; both parents retired; lineage recorded.
    function test_nn_same_line_foal_matches_twin() public {
        uint256 a = _starter(BOB, 0);
        uint256 b = _starter(BOB, 0);
        assertEq(engine.brainKind(a), 2, "Genesis starters are NN");
        uint256 t0 = usdc.balanceOf(treasury);
        uint256 child = _breed(BOB, a, b);
        assertEq(child, 3, "pet ids 1, 2, then the foal");
        assertEq(engine.brainKind(child), 2, "the foal takes the parents' kind");
        assertEq(_wordsHash(child), FOAL_LADDER_X_LADDER, "foal words = the twin's breedBrains");
        assertEq(usdc.balanceOf(treasury) - t0, breeding.BREED_FEE(), "2 USDC breed fee unchanged");
        assertTrue(breeding.retired(a) && breeding.retired(b), "both parents retire");
        (uint256 stud, uint256 dam, uint32 gen) = breeding.lineage(child);
        assertEq(stud, a);
        assertEq(dam, b);
        assertEq(gen, 1);
        assertEq(petNFT.ownerOf(child), BOB);
        assertEq(game.healthOfToken(a), 4, "a retired NN stud grades RETIRED");
    }

    /// Cross-line NN parents (ladder x ring) breed too (kind match is the only
    /// on-chain rule); the foal is pinned to the twin.
    function test_nn_cross_line_foal_matches_twin() public {
        uint256 a = _starter(BOB, 0);
        uint256 b = _starter(BOB, 1);
        uint256 child = _breed(BOB, a, b);
        assertEq(engine.brainKind(child), 2);
        assertEq(_wordsHash(child), FOAL_LADDER_X_RING, "cross-line foal words = the twin's");
    }

    /// A tabular hatched pet x an NN starter: KindMismatch, refused before any
    /// fee moves (no USDC, no retirement, no mint).
    function test_mixed_kinds_refused_before_fees() public {
        vm.prank(BOB);
        uint256 tab = game.createPet("tab");
        uint256 nn = _starter(BOB, 0);
        uint256 u0 = usdc.balanceOf(BOB);
        uint256 minted = petNFT.totalMinted();
        vm.prank(BOB);
        vm.expectRevert(Breeding.KindMismatch.selector);
        breeding.breed(nn, tab);
        vm.prank(BOB);
        vm.expectRevert(Breeding.KindMismatch.selector);
        breeding.breed(tab, nn);
        assertEq(usdc.balanceOf(BOB), u0, "no fee taken");
        assertFalse(breeding.retired(nn) || breeding.retired(tab), "nobody retired");
        assertEq(petNFT.totalMinted(), minted, "no foal minted");
    }

    /// Tabular x tabular still breeds a TABULAR foal (unchanged path).
    function test_tabular_parents_unchanged() public {
        vm.startPrank(BOB);
        uint256 a = game.createPet("a");
        uint256 b = game.createPet("b");
        vm.stopPrank();
        uint256 child = _breed(BOB, a, b);
        assertEq(engine.brainKind(child), 0, "tabular foal");
    }

    /// The stud market works for NN: alice breeds her NN dam with bob's listed
    /// NN stud, paying bob's BYTES stud fee.
    function test_nn_stud_market() public {
        uint256 stud = _starter(BOB, 2);
        uint256 dam = _starter(ALICE, 2);
        h.grantBytesMinter(address(this));
        token.mint(ALICE, 100);
        vm.prank(BOB);
        breeding.listStud(stud, 25);
        uint256 child = _breed(ALICE, stud, dam);
        assertEq(petNFT.ownerOf(child), ALICE);
        assertEq(engine.brainKind(child), 2);
        assertEq(token.balanceOf(BOB), 25, "stud fee to the stud's owner");
        assertEq(token.balanceOf(ALICE), 75);
    }

    /// The foal is a campaign ROOT: it buds into a world (WorldCampaign.budFromPet
    /// copies its NN brain, kind-matched) and the bud trains.
    function test_nn_foal_buds_into_the_campaign() public {
        uint256 a = _starter(BOB, 1);
        uint256 b = _starter(BOB, 1);
        uint256 child = _breed(BOB, a, b);
        vm.prank(BOB);
        wc.budFromPet(w1, 0, child, 0xF0A1);
        uint256 bud = wc.budCarId(BOB, w1, 0);
        assertEq(engine.brainKind(bud), 2, "an NN bud of the foal");
        vm.prank(BOB);
        wc.train(w1, 0, 0, 16);
        (bool exists,, uint32 races,,) = wc.budInfo(BOB, w1, 0);
        assertTrue(exists);
        assertEq(races, 16);
    }
}
