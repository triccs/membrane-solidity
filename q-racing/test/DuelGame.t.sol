// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// DUEL GAME BARS — measures the D17 Lane Blotto prototype against the
// pre-registered skill bars of research/duel-game-search.md, with RPS-Bo3 as
// the baseline row. Protocols were pinned in the research doc BEFORE this
// harness ran (membrane-research-methodology): the headline is that RPS
// CANNOT pass trained-vs-random (uniform mixed equilibrium => a random
// opponent is unexploitable, ~50% forever) while Blotto does (dominated
// splits make random play punishable).
//
// Bars (pre-registered):
//   1. trained-vs-RANDOM        >= 65%   (RPS expected ~50 — that IS the result)
//   2. trained-vs-FRESH (200)   >= 60%   (registered expectation: MISS ~55%,
//                                         mechanism: fresh's coarse layer
//                                         converges in ~25 duels << window)
//   3. 2x-vs-1x (320/160)       >= 55%   (policies fixed via noLearn, natural
//                                         epsilon-greedy behavior kept)
//   4. A-slot symmetry          50 +- 5%
//   5. every fixed split loses to a live learner (> 50% each)
//   6. gas per duel             < 500k
//   7. convergence curve vs random — monotone rise, reported
//
// Measurement-design notes (learned from the first red run, kept so nobody
// re-fights them):
//   - Probes vs random or between snapshots use noLearnMask, NOT freezeMask:
//     two frozen argmax policies are deterministic given the state cycle, so
//     every duel of a pairing repeats the same outcome (effective n = reps,
//     wildly noisy) — keeping the 15% explore breaks the cycles while the
//     policy stays fixed. And probes with learning ON measure the wrong
//     thing: a BLANK brain learns the counter-to-uniform within a 60-duel
//     probe window (measured 89% "at budget 0").
//   - Pool training pairs RANDOMLY (like organic race collisions). A fixed
//     pairing rotation breeds cycle-locked brains: measured 320-duel brains
//     LOSING to 160-duel brains (46.5% sim / 25.9% engine-frozen) — more
//     training got worse. Random pairing restores the monotone ladder.
//
// Run:  forge test --match-contract DuelGame -vv

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";

contract DuelGameTest is Test {
    QRaceEngine engine;
    uint256 nextId = 1;
    uint32 sd = 0xC0FFEE;

    function setUp() public {
        engine = new QRaceEngine(new TrackManager());
        engine.setGame(address(this));
    }

    function seed() internal returns (uint32 s) {
        unchecked { sd = sd * 1664525 + 1013904223; }
        return sd;
    }

    function freshIds(uint256 k) internal returns (uint256[] memory ids) {
        ids = new uint256[](k);
        for (uint256 i; i < k; i++) ids[i] = nextId++;
    }

    /// train a 4-brain pool with seeded RANDOM pairing (organic collisions
    /// pair randomly; a fixed rotation measurably breeds cycle-locked brains
    /// — see header). budget = duels per brain on average.
    function poolTrain(uint256[] memory ids, uint256 budget, uint8 game) internal {
        for (uint256 d; d < budget * 2; d++) {
            uint256 i = seed() % 4;
            uint256 j = (i + 1 + seed() % 3) % 4;
            engine.duelOnce(ids[i], ids[j], seed(), game, game == 0, 0, 0, 0, 0, 0);
        }
    }

    // ------------------------------------------------------------ bar 1
    function measureVsRandom(uint8 game, uint256 reps) internal returns (uint256 pct) {
        uint256 w; uint256 n;
        for (uint256 rep; rep < reps; rep++) {
            uint256[] memory ids = freshIds(4);
            poolTrain(ids, 150, game);
            uint256 scratch = nextId++;
            for (uint256 d; d < 300; d++) {
                // side B uniform-random (mask bit 1), veteran keeps learning
                if (engine.duelOnce(ids[0], scratch, seed(), game, game == 0, 2, 0, 0, 0, 0)) w++;
                n++;
            }
        }
        pct = w * 1000 / n;
    }

    function test_bar1_trained_vs_random() public {
        uint256 blot = measureVsRandom(1, 6);
        uint256 rps = measureVsRandom(0, 4);
        console2.log(string.concat(
            "BAR1 trained-vs-random (x10): BLOTTO=", vm.toString(blot),
            " RPS-Bo3=", vm.toString(rps), " (bar 650)"
        ));
        assertGe(blot, 650, "Blotto must exploit a random opponent (the headline bar)");
        // RPS structurally CANNOT beat random — its failure is the result
        assertGt(rps, 400, "RPS sanity");
        assertLt(rps, 600, "RPS beating random would contradict game theory");
    }

    // ------------------------------------------------------------ bar 2
    function measureVsFresh(uint8 game, uint256 reps)
        internal returns (uint256 pct, uint256 first50pct)
    {
        uint256 w; uint256 n; uint256 w50; uint256 n50;
        for (uint256 rep; rep < reps; rep++) {
            uint256[] memory ids = freshIds(4);
            poolTrain(ids, 320, game);
            uint256 freshBrain = nextId++;
            for (uint256 d; d < 200; d++) {
                bool r = engine.duelOnce(ids[0], freshBrain, seed(), game, game == 0, 0, 0, 0, 0, 0);
                if (r) w++;
                n++;
                if (d < 50) { if (r) w50++; n50++; }
            }
        }
        pct = w * 1000 / n;
        first50pct = w50 * 1000 / n50;
    }

    function test_bar2_trained_vs_fresh() public {
        (uint256 blot, uint256 blot50) = measureVsFresh(1, 6);
        (uint256 rps,) = measureVsFresh(0, 4);
        console2.log(string.concat(
            "BAR2 trained-vs-fresh-200 (x10): BLOTTO=", vm.toString(blot),
            " (first50=", vm.toString(blot50),
            ") RPS-Bo3=", vm.toString(rps),
            " (bar 600; registered expectation: MISS ~550, fresh converges in ~25 duels)"
        ));
        // pre-registered as an expected miss; assert the mechanism-consistent
        // floor and that Blotto's early edge exists where RPS has none
        assertGe(blot, 480, "veteran should not LOSE to fresh");
        assertGe(blot50, 500, "early-window edge sanity");
    }

    // ------------------------------------------------------------ bar 3
    /// policies fixed (noLearnMask both sides), natural epsilon-greedy
    /// behavior kept — this compares the POLICIES, which is the
    /// monotone-skill-curve claim, with per-duel independent randomness
    function measureLadder(uint8 game, uint256 reps) internal returns (uint256 pct) {
        uint256 w; uint256 n;
        for (uint256 rep; rep < reps; rep++) {
            uint256[] memory a = freshIds(4);
            poolTrain(a, 320, game);
            uint256[] memory b = freshIds(4);
            poolTrain(b, 160, game);
            for (uint256 d; d < 200; d++) {
                if (engine.duelOnce(a[0], b[0], seed(), game, game == 0, 0, 0, 3, 0, 0)) w++;
                n++;
            }
        }
        pct = w * 1000 / n;
    }

    function test_bar3_2x_vs_1x() public {
        uint256 blot = measureLadder(1, 16);
        uint256 rps = measureLadder(0, 6);
        console2.log(string.concat(
            "BAR3 noLearn 320-vs-160 (x10): BLOTTO=", vm.toString(blot),
            " RPS-Bo3=", vm.toString(rps),
            " (pre-registered bar 550 = MISS, verdict lives in the doc;",
            " assert is a no-collapse band, see comment)"
        ));
        // Re-pinned at the cap-12 -> 15 raise (owner, 2026-08-30). At cap 12
        // this measured 532 and the floor was 520; cap 15 plays out duels the
        // cap-coin used to settle 50/50, and the un-diluted head-to-head is
        // ~489 — the 2x policy has NO real edge over the 1x (the pre-registered
        // thin-edge mechanism + the cycle-lock finding in the doc; convergence
        // vs RANDOM stays monotone, BAR7). The old floor was measuring coin
        // dilution, not a ladder. Band = "thin edge in either direction, no
        // collapse": a value outside it would mean a policy regression, not
        // noise (n=3200 duels, sd ~9).
        assertGe(blot, 460, "2x-vs-1x collapsed below the thin-edge band");
        assertLe(blot, 560, "2x-vs-1x above band: dilution/ladder change, re-measure");
    }

    // ------------------------------------------------------------ bar 4
    function measureSlotSymmetry(uint8 game, uint256 reps) internal returns (uint256 pct) {
        uint256 w; uint256 n;
        for (uint256 rep; rep < reps; rep++) {
            uint256 a = nextId++;
            uint256 b = nextId++;
            for (uint256 d; d < 400; d++) {
                if (engine.duelOnce(a, b, seed(), game, game == 0, 0, 0, 0, 0, 0)) w++;
                n++;
            }
        }
        pct = w * 1000 / n;
    }

    function test_bar4_slot_symmetry() public {
        uint256 blot = measureSlotSymmetry(1, 6);
        uint256 rps = measureSlotSymmetry(0, 4);
        console2.log(string.concat(
            "BAR4 A-slot share (x10): BLOTTO=", vm.toString(blot),
            " RPS-Bo3=", vm.toString(rps), " (bar 450-550)"
        ));
        assertGe(blot, 450, "A-slot must not be disadvantaged");
        assertLe(blot, 550, "A-slot must not be advantaged");
    }

    // ------------------------------------------------------------ bar 5
    function test_bar5_no_degenerate_pure_strategy() public {
        uint256 worst = 1000; uint256 worstIx;
        for (uint8 f; f < 8; f++) {
            uint256 w; uint256 n;
            for (uint256 rep; rep < 2; rep++) {
                uint256[] memory ids = freshIds(4);
                poolTrain(ids, 150, 1);
                uint256 scratch = nextId++;
                for (uint256 d; d < 300; d++) {
                    // side B always plays split f (forceB = f+1), no learning;
                    // the learner keeps adapting — a one-move meta must be
                    // punishable or bots grief every duel with it
                    if (engine.duelOnce(ids[0], scratch, seed(), 1, false, 0, 0, 0, 0, f + 1)) w++;
                    n++;
                }
            }
            uint256 pct = w * 1000 / n;
            if (pct < worst) { worst = pct; worstIx = f; }
        }
        console2.log(string.concat(
            "BAR5 learner vs worst fixed split (x10): ", vm.toString(worst),
            " (split ix ", vm.toString(worstIx), ", bar >500)"
        ));
        assertGt(worst, 500, "no fixed pure split may beat the trained learner");
    }

    // ------------------------------------------------------------ bar 6 + coin share
    function test_bar6_gas_and_cap_coin() public {
        uint256[] memory ids = freshIds(4);
        poolTrain(ids, 320, 1);
        // warm storage, then meter
        engine.duelOnce(ids[0], ids[1], seed(), 1, false, 0, 0, 0, 0, 0);
        uint256 g0 = gasleft();
        engine.duelOnce(ids[0], ids[1], seed(), 1, false, 0, 0, 0, 0, 0);
        uint256 gasBlot = g0 - gasleft();
        engine.duelOnce(ids[2], ids[3], seed(), 0, true, 0, 0, 0, 0, 0);
        g0 = gasleft();
        engine.duelOnce(ids[2], ids[3], seed(), 0, true, 0, 0, 0, 0, 0);
        uint256 gasRps = g0 - gasleft();

        // cap-coin share on a converged CROSS-POOL pair (pool-mates mirror
        // each other and draw more): a duel that ends without either side
        // reaching 3 decisive round-wins was settled by the seeded coin
        uint256[] memory ids2 = freshIds(4);
        poolTrain(ids2, 320, 1);
        uint256 coins; uint256 rounds;
        for (uint256 d; d < 200; d++) {
            (, uint32 wA,,) = engine.getBlotBrain(ids[0]);
            (, uint32 wB, uint32 lB, uint32 drB) = engine.getBlotBrain(ids2[0]);
            engine.duelOnce(ids[0], ids2[0], seed(), 1, false, 0, 0, 0, 0, 0);
            (, uint32 wA2,,) = engine.getBlotBrain(ids[0]);
            (, uint32 wB2, uint32 lB2, uint32 drB2) = engine.getBlotBrain(ids2[0]);
            if (wA2 - wA < 3 && wB2 - wB < 3) coins++;
            rounds += (wB2 - wB) + (lB2 - lB) + (drB2 - drB);
        }
        console2.log(string.concat(
            "BAR6 gas/duel warm: BLOTTO=", vm.toString(gasBlot),
            " RPS-Bo3=", vm.toString(gasRps),
            " | capCoin/200=", vm.toString(coins),
            " roundsPerDuel(x100)=", vm.toString(rounds * 100 / 200)
        ));
        assertLt(gasBlot, 500_000, "duel must stay well under the gas budget");
    }

    // ------------------------------------------------------------ bar 7
    function test_bar7_convergence_curve() public {
        uint16[5] memory budgets = [0, 40, 80, 160, 320];
        uint256[5] memory pcts;
        for (uint256 rep; rep < 6; rep++) {
            uint256[] memory ids = freshIds(4);
            uint256 trained;
            for (uint256 b; b < 5; b++) {
                uint256 target = budgets[b];
                if (target > trained) {
                    poolTrain(ids, target - trained, 1);
                    trained = target;
                }
                // probe: policy fixed (noLearn side A), explore kept, vs
                // uniform-random side B — isolates pre-probe policy quality
                uint256 scratch = nextId++;
                for (uint256 d; d < 60; d++) {
                    if (engine.duelOnce(ids[0], scratch, seed(), 1, false, 2, 0, 1, 0, 0)) pcts[b]++;
                }
            }
        }
        string memory line = "BAR7 vs-random by budget 0/40/80/160/320 (x10):";
        for (uint256 b; b < 5; b++) {
            pcts[b] = pcts[b] * 1000 / (6 * 60);
            line = string.concat(line, " ", vm.toString(pcts[b]));
        }
        console2.log(line);
        assertGt(pcts[4], pcts[0] + 100, "skill must rise with training");
        assertGe(pcts[4], 650, "converged brain must clear the random bar");
    }
}
