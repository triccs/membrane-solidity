// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// REGISTER-DAILIES — the launch path the 2026-10-02 audit found inert (item 9:
// no script called registerDaily). One test, the whole operator + player path
// on the REAL contracts:
//   DeployStack (Deploy.s.sol / DeployMainnet.s.sol's routine)
//   -> RegisterWorlds' content (W1-W5 gated + venues + W6 farm)
//   -> RegisterStarters (the three NN founder lines)
//   -> RegisterDailies (script/DailiesSetup.sol: mazes, daily ghosts, rewards,
//      trial-track wager ghosts)
//   -> a player mints a Genesis starter (3 USDC), buds it into W1 (1 USDC),
//      raises it through the probe-gated curriculum (train 16 / probe, the
//      documented protocol) and certifies it,
//   -> claims the SOLO daily (paid the registered reward), commits + settles
//      the DAILY ghost wager and the TRIAL-TRACK ghost wager.

import {Test, Vm} from "forge-std/Test.sol";
import {StackHarness} from "./StackHarness.sol";
import {DailiesSetup} from "../script/DailiesSetup.sol";
import {GhostImport} from "../script/GhostImport.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {Bytes} from "../src/Bytes.sol";
import {WorldCampaign} from "../src/WorldCampaign.sol";
import {WorldLoops} from "../src/WorldLoops.sol";
import {Genesis} from "../src/Genesis.sol";
import {MockUSDC} from "../src/MockUSDC.sol";

contract RegisterDailiesTest is Test {
    StackHarness h;
    QRaceEngine engine;
    Bytes token;
    WorldCampaign wc;
    WorldLoops wl;
    Genesis genesis;
    MockUSDC usdc;
    uint32[6] W;
    DailiesSetup.Result res;

    address constant P = address(0xDA11E5);

    function setUp() public {
        vm.warp(20_830 days + 3_600); // after every measured calibration / held-out day
        vm.roll(1000);
        h = new StackHarness();
        h.deploy();
        W = h.registerWorlds();
        h.importStarters(vm.readFile("script/data/genesis-stars.json"));
        res = h.registerDailies(W, vm.readFile(GhostImport.DATA_PATH));
        engine = h.c_engine();
        token = h.c_token();
        wc = h.c_wc();
        wl = h.c_wl();
        genesis = h.c_genesis();
        usdc = h.c_usdc();
    }

    /// The registration itself: every world live with its reward (= the max
    /// stake of both wagers), its imported NN daily ghost and today's maze;
    /// the trial-track wager ghost on the four racing worlds only.
    function test_registration_covers_w1_to_w6() public {
        for (uint256 i; i < 6; i++) {
            assertTrue(wl.dailyLive(W[i]), "daily live");
            assertEq(wl.dailyReward(W[i]), DailiesSetup.DEFAULT_REWARD, "reward registered");
            assertEq(wl.wagerMaxStake(W[i]), DailiesSetup.DEFAULT_REWARD, "max stake = the reward");
            assertTrue(res.dailyGhost[i], "the shipped data has a ghost for every world");
            uint256 g = GhostImport.carIdOf(GhostImport.GHOST_CAR_BASE_DEFAULT, i + 1);
            assertEq(wl.dailyGhostOf(W[i]), g, "daily ghost registered");
            assertGe(engine.brainKind(g), 2, "an NN ghost");
            assertTrue(wl.dailyMazeSpecOf(W[i]).w != 0, "daily maze spec registered");
            (bool ok,) = wl.rollDaily(W[i]);
            assertTrue(ok, "today's maze rolls");
            bool racing = i < 4;
            assertEq(wl.worldGhostLive(W[i]), racing, "trial-track wager ghost on racing worlds only");
            assertEq(res.trialWager[i], racing);
            if (racing) assertEq(wl.worldGhost(W[i]), g, "one ghost per world for both wagers");
        }
        // re-runnable: a second run is a no-op overwrite
        h.registerDailies(W, vm.readFile(GhostImport.DATA_PATH));
        assertEq(wl.dailyReward(W[0]), DailiesSetup.DEFAULT_REWARD);
    }

    /// The documented player protocol on one world, slot 0: every rung in
    /// order, train 16 + probe until it graduates (cap 800 races per rung),
    /// then up to 5 Trials. Returns certified.
    function _raise(uint32 w, uint256 pet) internal returns (bool cert) {
        for (uint32 life; life < 4 && !cert; life++) {
            vm.prank(P);
            wc.budFromPet(w, 0, pet, uint32(uint256(keccak256(abi.encodePacked("RD.walk", life)))));
            (uint256[] memory rungs,,,,,,) = wc.worldInfo(w);
            bool ok = true;
            for (uint256 r; r < rungs.length && ok; r++) {
                uint32 spent;
                while (true) {
                    vm.prank(P);
                    wc.train(w, 0, r, 16);
                    spent += 16;
                    vm.prank(P);
                    (, bool gr,,) = wc.probe(w, 0, r);
                    if (gr) break;
                    if (spent >= 800) { ok = false; break; }
                }
            }
            if (!ok) continue;
            for (uint256 a; a < 5 && !cert; a++) {
                vm.prank(P);
                (, cert) = wc.trial(w, 0);
            }
        }
    }

    function test_player_claims_daily_and_settles_both_wagers() public {
        usdc.mint(P, 10e6);
        vm.startPrank(P);
        usdc.approve(address(genesis), type(uint256).max);
        usdc.approve(address(wc), type(uint256).max);
        uint256 pet = genesis.mintStarter(1); // the ring line
        vm.stopPrank();
        assertTrue(_raise(W[0], pet), "the W1 bud certified through the gated curriculum");

        // SOLO daily: achieved -> pays the registered reward once
        uint256 b0 = token.balanceOf(P);
        vm.prank(P);
        (bool achieved,) = wl.claimDaily(W[0], 0);
        assertTrue(achieved, "a W1-certified bud finishes the W1 daily");
        assertEq(token.balanceOf(P) - b0, DailiesSetup.DEFAULT_REWARD, "paid the registered reward");

        // DAILY ghost wager: burn the stake at commit, settle permissionlessly
        uint256 stake = DailiesSetup.DEFAULT_REWARD; // the max stake
        b0 = token.balanceOf(P);
        vm.prank(P);
        wl.commitDailyWager(W[0], 0, stake);
        assertEq(b0 - token.balanceOf(P), stake, "stake burned at commit");
        (,,, uint64 tb,,,,,) = wl.dailyWagers(P);
        vm.roll(uint256(tb) + 1);
        vm.prank(address(0xBEEF)); // permissionless settle
        (bool settled, bool won) = wl.settleDailyWager(P);
        assertTrue(settled, "daily ghost wager settled");
        assertEq(token.balanceOf(P), b0 - stake + (won ? 2 * stake : 0), "double-or-nothing");

        // TRIAL-TRACK ghost wager on the same world, same model
        b0 = token.balanceOf(P);
        vm.prank(P);
        wl.challengeWorldGhost(W[0], 0, 1);
        (,,, tb,,,,,) = wl.ghostCommits(P);
        vm.roll(uint256(tb) + 1);
        vm.prank(address(0xC4A2)); // anyone may settle
        (settled, won) = wl.settleWorldGhost(P);
        assertTrue(settled, "trial-track ghost wager settled");
        assertEq(token.balanceOf(P), b0 - 1 + (won ? 2 : 0), "double-or-nothing");
    }
}
