// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// NEURAL BRAIN SIMULATION — research harness, not a regression test.
//
// Stage-0 spike for evolving the tabular Q-table into a quantized MLP
// (src/QBrainNet.sol). Produces the load-bearing gas numbers and a
// learning sanity check. Excluded from the default forge test run by the
// test/*Sim.t.sol glob; run with:
//   FOUNDRY_PROFILE=sims forge test --match-contract NeuralBrainSim -vv
import {Test} from "forge-std/Test.sol";
import {console2} from "forge-std/console2.sol";
import {QBrainNet} from "../src/QBrainNet.sol";

contract NeuralBrainSim is Test {
    QBrainNet net;

    function setUp() public {
        net = new QBrainNet();
        net.initWeights(0xBEEF);
    }

    function test_gasReport() public {
        uint256 mintGas = net.initWeights(0xBEEF);
        uint256 loadGas = net.probeLoad();
        (, uint256 fwdGas,) = net.probeForward(64, 42);
        uint256 perFwd = fwdGas / 64;
        (uint256 tLoad, uint256 trainGas, uint256 flushGas) = net.probeTrainRace(100, 42, 100_000);
        uint256 perTrain = trainGas / 100;

        console2.log("=== QBrainNet Stage-0 gas (28->16->4 int8 MLP, 17 words) ===");
        console2.log("brain mint (initWeights)        ", mintGas);
        console2.log("weight load, cold 17 SLOADs     ", loadGas);
        console2.log("forward pass (avg of 64)        ", perFwd);
        console2.log("TD train step (avg of 100)      ", perTrain);
        console2.log("weight flush 17 SSTOREs (cold)  ", flushGas);
        console2.log("train-race analogue L+100T+F    ", tLoad + trainGas + flushGas);

        // Projected per-race inference overhead if wired into simulateTick
        // with the existing per-state in-race cache (forward only on first
        // visit of a state per car): 4 cars x uniqueStates x perFwd + 4 loads.
        console2.log("--- projected added race gas (4 cars, incl. weight loads) ---");
        uint256 base = 4 * loadGas;
        console2.log("  20 unique states/car ", base + 4 * 20 * perFwd);
        console2.log("  60 unique states/car ", base + 4 * 60 * perFwd);
        console2.log(" 100 unique states/car ", base + 4 * 100 * perFwd);
        // no-cache worst case: every tick, every car (100 ticks)
        console2.log(" no-cache 400 forwards ", base + 400 * perFwd);

        // Loose ceilings so a silent kernel regression still screams.
        assertLt(perFwd, 20_000, "forward pass over 20k gas");
        assertLt(perTrain, 80_000, "train step over 80k gas");
        assertLt(loadGas, 60_000, "weight load over 60k gas");
    }

    function test_learningSanity() public {
        uint32 EVAL_TRIALS = 500;
        uint256 before = net.evalGreedyAccuracy(EVAL_TRIALS, 7);
        net.trainSynthetic(3000, 1337, 100_000);
        uint256 after_ = net.evalGreedyAccuracy(EVAL_TRIALS, 7);

        console2.log("=== learning sanity (greedy accuracy /", uint256(EVAL_TRIALS), "trials) ===");
        console2.log("before training ", before);
        console2.log("after 3000 steps", after_);

        // int8 TD backprop must actually learn the flag-preference task
        assertGt(after_, before, "no improvement from training");
        assertGt(after_, (uint256(EVAL_TRIALS) * 65) / 100, "below 65% accuracy");
    }
}
