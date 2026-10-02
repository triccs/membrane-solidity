// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// GENESIS <-> POCKETGP <-> WORLDCAMPAIGN WIRING — end-to-end regression (DEFAULT
// profile). Owner ruling 2026-09-27 (#3): the three starter LINES are owner-
// registered unowned brains; players mint their own bud of a line through
// Genesis. That starter must be a FIRST-CLASS pet in BOTH the PocketGP care/tier
// loop and the WorldCampaign evolution tree ("ONE GAME — one citizenship",
// research/DEV-NOTES.md).
//
// FAILING-FIRST evidence: this suite was run against the pre-wiring tree
// (Genesis minting via a PocketGP.setPetMinter grant) and 3/6 failed —
// isPocketGPPet ("PocketGP knows the starter"), races_andEarnsHealthy
// (health 0 != 3) and nnStarterBornGraduated; the three WorldCampaign-side /
// tabular-training tests already passed.
//
// What was broken before the wiring (Genesis minted the PetNFT directly via a
// setPetMinter grant, so PocketGP never wrote a Pet record for the token):
//   - getPetByToken(id).exists == false -> healthOfToken is UNRATED forever, so
//     the pet can never become HEALTHY (the Wagers/Tournament entry gate) no
//     matter how many races it finishes; PetLens reads it as "not a pet"
//     (ownerOfToken == 0, scoutable false, empty card);
//   - fedTs == 0 -> the pet is born STARVING (mood 1, race eps 16 vs 3);
//   - seedBase == 0 for EVERY starter (shared training seed walk);
//   - bred == false and not graduated -> PocketGP training would hit the
//     inherited certified brain with the fresh eps-90 ramp — the regime
//     finding #18/#19 measured as destroying certified transfer in <=80 races.
// WorldCampaign itself only needs PetNFT.ownerOf, so budFromPet/train/trial
// already worked; this test pins that they keep working on a Genesis pet.

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PocketGP} from "../src/PocketGP.sol";
import {Bytes} from "../src/Bytes.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {PetLens} from "../src/PetLens.sol";
import {Genesis} from "../src/Genesis.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TrackData} from "../script/TrackData.sol";

contract GenesisWiringTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    PocketGP game;
    Bytes token;
    PetNFT petNFT;
    PetLens lens;
    Genesis genesis;
    WorldCampaign wc;
    MockCDT usdc; // fee token stand-in (plain ERC20 surface)
    address constant TREASURY = address(0x7EA5);

    uint256 rookie;
    uint256 rookie2; // never-trained-by-id twin -> the WC trial track
    uint32 w1;

    uint256 constant STAR_TAB = 0x57A00001; // tabular line (trained here -> finishes)
    uint256 constant STAR_NN = 0x57A00002;  // NN line (kind 2)

    function setUp() public {
        vm.warp(1_800_000_000);
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        usdc = new MockCDT();
        game = new PocketGP(engine, tm, IERC20(address(usdc)));
        tm.setGame(address(game));
        token = new Bytes(address(game));
        game.setToken(token);
        petNFT = new PetNFT(address(game));
        game.setPetNFT(petNFT);
        game.setTreasury(TREASURY);
        engine.setGame(address(game));
        engine.setCaller(address(this), true);
        lens = new PetLens(game, petNFT);

        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        rookie = tm.addTrack(w, h, tiles);
        (uint8 pw, uint8 ph, bytes memory pt) = TrackData.ROOKIE_PAVED();
        rookie2 = tm.addTrack(pw, ph, pt); // tile-distinct trial

        PocketGP.Tier memory t;
        t.trackId = rookie;
        t.purse = [uint32(25), 12, 5, 2];
        t.rivalEpsPct = 60; // weak field: a trained starter wins/finishes
        t.rivalIds = [uint256(0x100001), 0x100002, 0x100003];
        game.setTier(0, t);

        // Genesis wiring exactly as the deploy scripts do it: an engine caller
        // (setBrainKind/breedBrains) that hatches THROUGH PocketGP (setGenesis).
        genesis = new Genesis(engine, game, IERC20(address(usdc)), TREASURY);
        engine.setCaller(address(genesis), true);
        game.setGenesis(address(genesis));

        wc = new WorldCampaign(engine, IPetNFTView(address(petNFT)), IERC20(address(usdc)), TREASURY);
        engine.setCaller(address(wc), true);
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = rookie;
        w1 = wc.registerWorld(rungs, rookie2, true);

        // Starter lines: a competent tabular rookie runner + an NN line.
        _trainStar(STAR_TAB, 200);
        engine.setBrainKind(STAR_NN, 2, 0x5EED);
        genesis.setStarterLine(0, STAR_TAB);
        genesis.setStarterLine(1, STAR_NN);

        usdc.mint(address(this), 1_000e18);
        usdc.approve(address(genesis), type(uint256).max);
        usdc.approve(address(wc), type(uint256).max);
    }

    function _trainStar(uint256 id, uint32 n) internal {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 s; s < n; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            uint256 drop = uint256(s) * 8 / 10;
            cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.seed = 0xAB00 + s * 137;
            cfg.alphaPpm = 100_000;
            engine.runRace(address(this), ids, rookie, cfg);
        }
    }

    // ---- PocketGP citizenship ------------------------------------------------

    function test_genesisPet_isPocketGPPet() public {
        uint256 id = genesis.mintStarter(0);
        assertEq(petNFT.ownerOf(id), address(this), "starter owned by the minter");
        PocketGP.Pet memory p = game.getPetByToken(id);
        assertTrue(p.exists, "PocketGP knows the starter (Pet record written)");
        assertGt(p.fedTs, 0, "born fed, not starving");
        assertTrue(p.seedBase != 0, "per-pet training seed origin assigned");
        assertTrue(p.bred, "inherited brain -> cooled training schedule");
        assertEq(lens.ownerOfToken(id), address(this), "PetLens sees the starter");
        assertTrue(lens.scoutableToken(id), "scoutable default like any hatched pet");
        // born fed + happy: production race nerves (3), not the starving 16.
        assertEq(lens.raceEpsOfToken(id), 3, "fed starter races at happy nerves");
    }

    function test_genesisPet_races_andEarnsHealthy() public {
        uint256 id = genesis.mintStarter(0); // the trained tabular line
        for (uint32 i; i < 4; i++) {
            game.race(id, 0, 100 + i);
        }
        assertEq(game.healthOfToken(id), 3, "4 finishing tier races -> HEALTHY (wager-eligible)");
    }

    function test_genesisPet_nnStarterBornGraduated() public {
        uint256 id = genesis.mintStarter(1); // NN line
        assertEq(engine.brainKind(id), 2, "kind-matched bud");
        assertTrue(game.graduated(id), "certified-stock NN starter is born frozen (finding #18/#19)");
        vm.expectRevert(PocketGP.PetGraduated.selector);
        game.train(id, 0);
        // no opt-out (2026-10-02, design audit #5): a retrained starter would
        // poison every later W1 bud (budFromPet copies the current brain)
        vm.expectRevert(PocketGP.PetGraduated.selector);
        game.resumeTraining(id);
        assertTrue(game.graduated(id));
    }

    function test_genesisPet_tabularStarterTrainsCooled() public {
        uint256 id = genesis.mintStarter(0);
        assertFalse(game.graduated(id) && engine.brainKind(id) != 0, "tabular never frozen by the flag");
        game.trainBatch(id, 0, 5);
        assertEq(game.getPetByToken(id).trainRaces, 5, "tabular starter trains (never graduates)");
        // cooled `bred` schedule (eps 20), not the fresh 90% ramp
        assertEq(lens.getPetCard(id).trainEpsPct, 20, "inherited brain trains cooled");
    }

    function test_genesisFee_isUsdcToTreasury() public {
        uint256 before = usdc.balanceOf(TREASURY);
        genesis.mintStarter(0);
        assertEq(usdc.balanceOf(TREASURY) - before, 3e6, "3 USDC (6 decimals) to the Treasury");
        wc.budFromPet(w1, 0, 1, 7);
        assertEq(usdc.balanceOf(TREASURY) - before, 4e6, "+1 USDC per budding");
    }

    // ---- WorldCampaign citizenship ------------------------------------------

    function test_genesisPet_budsTrainsTrials() public {
        uint256 id = genesis.mintStarter(0);
        wc.budFromPet(w1, 0, id, 4242);
        (bool exists, bool cert,,, uint256 carId) = wc.budInfo(address(this), w1, 0);
        assertTrue(exists, "bud rooted from a Genesis starter");
        assertFalse(cert);
        assertEq(engine.brainKind(carId), 0, "bud inherits the starter's kind");
        // disjoint id space: the bud carId can never be a PetNFT id
        assertGt(carId, petNFT.totalMinted());
        wc.train(w1, 0, 0, 16);
        (uint32 meanX10, bool certified) = wc.trial(w1, 0);
        assertLt(meanX10, 1000, "the starter-rooted bud finishes its Trial");
        assertTrue(certified, "a trained-line starter bud certifies the easy world");
        vm.expectRevert(WorldCampaign.BudIsCertified.selector);
        wc.train(w1, 0, 0, 1);
    }

    function test_genesisPet_transferredOwnerCanBud() public {
        uint256 id = genesis.mintStarter(0);
        address bob = address(0xB0B);
        petNFT.transferFrom(address(this), bob, id);
        vm.expectRevert(WorldCampaign.NotYourPet.selector);
        wc.budFromPet(w1, 0, id, 1);
        usdc.mint(bob, 10e18);
        vm.startPrank(bob);
        usdc.approve(address(wc), type(uint256).max);
        wc.budFromPet(w1, 0, id, 1);
        vm.stopPrank();
        (bool exists,,,,) = wc.budInfo(bob, w1, 0);
        assertTrue(exists);
    }
}
