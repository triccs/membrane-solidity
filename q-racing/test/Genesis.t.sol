// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// GENESIS REGRESSION TEST — DEFAULT profile (fast, no research sim).
//
// The starter ceremony (owner ruling 2026-09-05): owner registers THREE
// certified starter lines; players mint a starter for 3 CDT and receive a
// mutated, kind-matched BUD of the chosen line. Covers line registration
// (owner-only, slot bounds), the mint happy path (3 CDT collected, PetNFT
// minted, brain is a kind-matched bud), the no-approval fee revert, multiple
// mints per wallet, and the three lines being distinct.

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {Genesis} from "../src/Genesis.sol";
import {PocketGP} from "../src/PocketGP.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

contract GenesisTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    PetNFT petNFT;
    PocketGP game;
    Genesis genesis;
    MockCDT cdt;
    address constant REV = address(0xD15); // revenue distributor sink

    // Three certified stars (carIds), one per line, with DISTINCT brain kinds so
    // "kind-matched bud" and "all three lines distinct" are both verifiable.
    uint256 constant STAR0 = 0xA0; // kind 0 (tabular)
    uint256 constant STAR1 = 0xA1; // kind 1 (NN linear)
    uint256 constant STAR2 = 0xA2; // kind 2 (NN MLP)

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

        // Auth: Genesis needs engine-caller rights (setBrainKind/breedBrains)
        // and PetNFT-minter rights (mint). The test contract itself becomes an
        // engine caller so it can seed the star brains below.
        engine.setCaller(address(genesis), true);
        engine.setCaller(address(this), true);

        // Seed the star brains at their DISTINCT kinds. STAR0 stays kind-0
        // (engine default). STAR1/STAR2 are NN — set the kind so breedBrains
        // takes the NN path and the minted bud inherits that kind.
        engine.setBrainKind(STAR1, 1, 0x51);
        engine.setBrainKind(STAR2, 2, 0x52);

        genesis.setStarterLine(0, STAR0);
        genesis.setStarterLine(1, STAR1);
        genesis.setStarterLine(2, STAR2);

        // The buyer (this contract) is funded + approved for the 3-CDT fee.
        cdt.mint(address(this), 1000e18);
        cdt.approve(address(genesis), type(uint256).max);
    }

    // ---- line registration --------------------------------------------------

    function test_setStarterLine_ownerOnly() public {
        vm.prank(address(0xBEEF));
        vm.expectRevert(Genesis.NotOwner.selector);
        genesis.setStarterLine(0, 0xDEAD);
    }

    function test_setStarterLine_slotBounds() public {
        vm.expectRevert(Genesis.BadLine.selector);
        genesis.setStarterLine(3, 0xDEAD);
    }

    function test_linesSet_counts_configured_lines() public {
        assertEq(genesis.linesSet(), 3, "all three set in setUp");
        uint256[3] memory lines = genesis.starterLines();
        assertEq(lines[0], STAR0);
        assertEq(lines[1], STAR1);
        assertEq(lines[2], STAR2);
        // re-pointing an already-set slot does not double-count
        genesis.setStarterLine(1, 0xBEEF);
        assertEq(genesis.linesSet(), 3, "re-point keeps count");
        assertEq(genesis.starterLines()[1], 0xBEEF);
    }

    // ---- mint happy path ----------------------------------------------------

    function test_mintStarter_collectsFee_mintsPet_kindMatchedBud() public {
        assertEq(cdt.balanceOf(REV), 0);
        uint256 id = genesis.mintStarter(1); // the NN-linear line

        // 3 CDT collected, routed to the RevenueDistributor
        assertEq(cdt.balanceOf(REV), genesis.MINT_FEE(), "3 CDT collected");
        assertEq(genesis.MINT_FEE(), 3e6, "ruled mint fee: 3 USDC (6 decimals)");

        // PetNFT minted to the caller
        assertEq(petNFT.ownerOf(id), address(this), "starter owned by minter");

        // brain is a kind-matched bud of the line (kind 1) with real weights
        assertEq(engine.brainKind(id), 1, "bud inherits the line's kind");
        (uint8 k, uint256[] memory words) = engine.getNNBrain(id);
        assertEq(k, 1);
        assertGt(words.length, 0, "NN bud has weights");
    }

    function test_mintStarter_tabularLine_kind0() public {
        uint256 id = genesis.mintStarter(0); // the tabular line
        assertEq(engine.brainKind(id), 0, "tabular bud is kind 0");
    }

    // ---- fee guard ----------------------------------------------------------

    function test_mintStarter_noApproval_reverts() public {
        address alice = address(0xA11CE);
        cdt.mint(alice, 100e18);   // alice HAS CDT but never approves Genesis
        vm.prank(alice);
        vm.expectRevert();         // MockCDT InsufficientAllowance
        genesis.mintStarter(0);
    }

    function test_mintStarter_unsetLine_reverts() public {
        Genesis fresh = new Genesis(engine, game, IERC20(address(cdt)), REV);
        vm.expectRevert(Genesis.LineNotSet.selector);
        fresh.mintStarter(0);
    }

    function test_mintStarter_badLine_reverts() public {
        vm.expectRevert(Genesis.BadLine.selector);
        genesis.mintStarter(3);
    }

    // ---- multiple mints + distinct lines ------------------------------------

    function test_multiple_mints_allowed() public {
        uint256 a = genesis.mintStarter(0);
        uint256 b = genesis.mintStarter(0);
        assertTrue(a != b, "each mint is a fresh token");
        assertEq(petNFT.ownerOf(a), address(this));
        assertEq(petNFT.ownerOf(b), address(this));
        assertEq(cdt.balanceOf(REV), 2 * genesis.MINT_FEE(), "each mint pays 3 CDT");
    }

    function test_all_three_lines_distinct() public {
        uint256 id0 = genesis.mintStarter(0);
        uint256 id1 = genesis.mintStarter(1);
        uint256 id2 = genesis.mintStarter(2);
        // Each starter inherits its line's distinct kind — three genuinely
        // different playstyles (the Pokemon-style majors).
        assertEq(engine.brainKind(id0), 0, "line 0 = tabular");
        assertEq(engine.brainKind(id1), 1, "line 1 = NN linear");
        assertEq(engine.brainKind(id2), 2, "line 2 = NN MLP");
        assertTrue(id0 != id1 && id1 != id2 && id0 != id2, "distinct tokens");
    }
}
