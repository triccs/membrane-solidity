// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// THE PROBE-GATED CURRICULUM — regression pins (default profile).
//
// Owner rulings 2026-09-30 (research/campaign-trials.md §4): a rung graduates on
// an eval-only PROBE of fresh family draws scored per race against a multiple of
// each draw's optimal time (+ review races over the graduated rungs); a graduated
// rung is locked; later-rung training rehearses graduated rungs 1 in 4 at half
// alpha; the pooled Trial certifies on >= 7 of 8 draws within 1.3x optimal.
//
// The bud is an NN (kind 2) — a W1-certified brain from the engine twin
// (test/fixtures/gate-nn.json), budded on chain with seed 1. EVERY expected value
// below (probe steps and bars, graduation, the post-training weight hash, the
// Trial) was computed by the byte-exact offline twin of this contract
// (research/campaign-trials.md §5), so this file pins contract == twin.

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {WorldBuilder} from "../script/WorldBuilder.sol";

contract WorldCampaignGateTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    PetNFT petNFT;
    WorldCampaign wc;
    MockUSDC usdc;
    WorldBuilder.BuildResult r;
    uint256 pet;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        petNFT = new PetNFT(address(this));
        usdc = new MockUSDC();
        wc = new WorldCampaign(engine, IPetNFTView(address(petNFT)), IERC20(address(usdc)), address(0xD15));
        engine.setCaller(address(this), true);
        engine.setCaller(address(wc), true);
        r = WorldBuilder.build(tm, wc);
        usdc.mint(address(this), 1_000e6);
        usdc.approve(address(wc), type(uint256).max);
        pet = petNFT.mint(address(this));
        string memory json = vm.readFile("test/fixtures/gate-nn.json");
        string[] memory raw = vm.parseJsonStringArray(json, ".words");
        uint256[] memory words = new uint256[](raw.length);
        for (uint256 i; i < raw.length; i++) words[i] = vm.parseUint(raw[i]);
        engine.setBrainKind(pet, 2, 1);
        engine.setNNBrainWeights(pet, words);
        wc.budFromPet(r.world1Id, 0, pet, 1);
    }

    function _wh() internal view returns (bytes32) {
        (, uint256[] memory w) = engine.getNNBrain(wc.budCarId(address(this), r.world1Id, 0));
        return keccak256(abi.encodePacked(w));
    }

    function _eq(uint16[] memory a, uint16[14] memory b, uint256 n) internal pure {
        assertEq(a.length, n, "races run");
        for (uint256 i; i < n; i++) assertEq(a[i], b[i]);
    }

    function test_gate_end_to_end() public {
        uint32 w1 = r.world1Id;
        assertEq(_wh(), 0x30e40fcc589039f389bbdf773cb29f1876adaaa2bfac05f19c518d5761df227d, "bud == twin bud");

        // rung 1 is locked until rung 0 graduates: training refused ...
        vm.expectRevert(WorldCampaign.RungLocked.selector);
        wc.train(w1, 0, 1, 1);
        // ... and a probe of it may pass but never graduates it
        (bool ok, bool gr, uint16[] memory st, uint16[] memory bars) = wc.probe(w1, 0, 1);
        assertTrue(ok);
        assertFalse(gr, "locked rung never graduates");
        _eq(st, [uint16(22), 23, 27, 31, 29, 30, 0, 0, 0, 0, 0, 0, 0, 0], 6);
        _eq(bars, [uint16(33), 35, 41, 47, 44, 45, 0, 0, 0, 0, 0, 0, 0, 0], 6);

        // rung 0 graduates on its probe (6 fresh J1 draws, greedy, <= 1.5x opt)
        (ok, gr, st, bars) = wc.probe(w1, 0, 0);
        assertTrue(ok && gr);
        _eq(st, [uint16(10), 12, 8, 12, 8, 10, 0, 0, 0, 0, 0, 0, 0, 0], 6);
        (uint64 grad, uint64 trainable, uint32 probes) = wc.rungState(address(this), w1, 0);
        assertEq(grad, 1);
        assertEq(trainable, 2, "rung 1 unlocked, rung 0 locked");
        assertEq(probes, 2);

        // a graduated rung never trains again (stop before overfitting)
        vm.expectRevert(WorldCampaign.RungGraduated.selector);
        wc.train(w1, 0, 0, 1);

        // training rung 1 REHEARSES rung 0 (race 4 of every 4) at the halved
        // alpha: the weights equal the twin's rehearsing run, not the
        // counterfactual 0x606a74b2... of a rehearsal-free run
        wc.train(w1, 0, 1, 4);
        assertEq(_wh(), 0x11477d22b31a03156221ca04a6ef1060d7dbe2791807d2921bc0966f1b027c46, "rehearsal pin");

        // rung 1 graduates; its probe now REVIEWS rung 0 (8 more races)
        (ok, gr, st,) = wc.probe(w1, 0, 1);
        assertTrue(ok && gr);
        _eq(st, [uint16(22), 23, 27, 31, 29, 30, 8, 10, 12, 8, 12, 8, 10, 12], 14);
        (ok, gr,,) = wc.probe(w1, 0, 2);
        assertTrue(ok && gr);
        (ok, gr, st,) = wc.probe(w1, 0, 3);
        assertTrue(ok && gr);
        _eq(st, [uint16(20), 18, 30, 36, 18, 18, 28, 12, 23, 30, 8, 29, 30, 8], 14);
        (grad, trainable,) = wc.rungState(address(this), w1, 0);
        assertEq(grad, 15);
        assertEq(trainable, 0);

        // the POOLED Trial: 8 fresh W1-family draws, all 8 within 1.3x optimal
        (uint32 mean, bool cert) = wc.trial(w1, 0);
        assertTrue(cert);
        assertEq(mean, 461);
        vm.expectRevert(WorldCampaign.BudIsCertified.selector);
        wc.train(w1, 0, 1, 1);
    }

    /// PROMOTION into a verb world: the budded brain is kind 3 (movement trunk
    /// and columns byte-exact, verb columns 0) and trains with the world's
    /// head-only mask. W3/W4 root from a CERTIFIED bud.
    function test_promotion_into_verb_worlds() public {
        uint32 w1 = r.world1Id;
        for (uint256 k; k < 4; k++) {
            (, bool g,,) = wc.probe(w1, 0, k);
            assertTrue(g, "graduates without training");
        }
        (, bool cert) = wc.trial(w1, 0);
        assertTrue(cert, "the fixture bud certifies W1 without training");
        wc.budFromBud(r.world3Id, 0, w1, 0, 7);
        wc.budFromBud(r.world4Id, 0, w1, 0, 8);
        uint256 c3 = wc.budCarId(address(this), r.world3Id, 0);
        uint256 c4 = wc.budCarId(address(this), r.world4Id, 0);
        assertEq(engine.brainKind(c3), 3, "W3 bud promoted");
        assertEq(engine.brainKind(c4), 3, "W4 bud promoted");
        // head-only training runs (JUMP column / strafe-fire columns)
        wc.train(r.world3Id, 0, 0, 2);
        wc.train(r.world4Id, 0, 0, 2);
        (,, uint32 races,,) = wc.budInfo(address(this), r.world3Id, 0);
        assertEq(races, 2);
    }

    function test_gate_admin_guards() public {
        uint32 w5 = r.world5Id; // EVENT_COUNT delivery world
        // no bud -> NoBud before anything else
        vm.expectRevert(WorldCampaign.NoBud.selector);
        wc.probe(w5, 0, 0);
        // an ungated (legacy registerWorld) world refuses probes
        uint256[] memory one = new uint256[](1);
        one[0] = r.w1Rungs[0];
        uint32 legacy = wc.registerWorld(one, r.jumpR0, true);
        wc.budFromPet(legacy, 0, pet, 7);
        vm.expectRevert(WorldCampaign.NotGated.selector);
        wc.probe(legacy, 0, 0);
        uint256[][] memory pools = new uint256[][](4);
        vm.expectRevert(WorldCampaign.AlreadySet.selector);
        wc.setCurriculum(r.world1Id, pools, new uint64[](0), WorldBuilder.gate());
        vm.expectRevert(WorldCampaign.AlreadySet.selector);
        wc.setTrialPool(r.world1Id, new uint256[](1), 13_000, 7);
        vm.expectRevert(WorldCampaign.AlreadySet.selector);
        wc.setBrainSpec(r.world3Id, 3, 0x100);
        // EVENT_COUNT worlds cannot take finish-time probes or pools
        uint256[][] memory p5 = new uint256[][](3);
        for (uint256 i; i < 3; i++) p5[i] = new uint256[](1);
        vm.expectRevert(WorldCampaign.BadWorld.selector);
        wc.setCurriculum(w5, p5, new uint64[](0), WorldBuilder.gate());
        // non-owner
        vm.prank(address(0xBEEF));
        vm.expectRevert(WorldCampaign.NotOwner.selector);
        wc.setBrainSpec(w5, 3, 0x100);
    }
}
