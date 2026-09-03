// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// NN PARITY SIMULATION — research harness, not a regression test.
//
// The v1 promotion gate for neural brains (research/neural-brain-spike.md
// staging): under IDENTICAL track / seed-walk / training budget, compare
// brain kinds 0 (tabular), 1 (linear head), 2 (MLP 72->16->4) on:
//   1. skill: mean solo steps at race eps 4 (x10, DNF=100) after training
//   2. dud rate: seeds whose greedy policy never finishes (ming == 999)
//   3. gas: first (cold) and last (warm) training-race gas, one eval race
//
// REDUCED SCALE by design (run one kind at a time; the full FairnessSim
// budget of 560 races x many seeds is deliberately not replicated here):
// S=4 seeds, budget 250, k=8 eval races. Same reference schedule shape as
// FairnessSim (90->15 decay walk, seedBase + s*137).
//
// Run ONE kind per invocation (keep machine load low):
//   FOUNDRY_PROFILE=sims forge test --match-test test_kind0_tabular -vv
//   FOUNDRY_PROFILE=sims forge test --match-test test_kind1_linear  -vv
//   FOUNDRY_PROFILE=sims forge test --match-test test_kind2_mlp     -vv
// Output: parseable console lines  NNPAR kind=<k> seed=<s> mx10=<..> ming=<..>

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {TrackData} from "../script/TrackData.sol";

contract NNParitySim is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256 track;

    uint8 constant SEEDS = 4;
    uint16 constant BUDGET = 250;
    uint8 constant EVAL_K = 8;
    uint16 constant DNF_STEPS = 100;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.LEGEND();
        track = tm.addTrack(w, h, tiles);
    }

    // ---- external phase helpers (fresh memory frame each call) ------------

    /// FairnessSim reference schedule (mode 0): eps 90 decaying to 15.
    function trainBrain(uint256 id, uint32 seedBase) external returns (uint256 a, uint256 b) {
        return this.trainBrainN(id, seedBase, BUDGET);
    }

    function trainBrainN(uint256 id, uint32 seedBase, uint16 budget)
        external
        returns (uint256 gasFirst, uint256 gasLast)
    {
        // Per-representation learning rate: shared-weight TD needs ~1/8 of
        // the tabular alpha (rookie discriminator: 0.1 -> DNF, 0.0125 ->
        // optimal 11 steps, 2026-09-03).
        uint32 alpha = engine.brainKind(id) == 0 ? 100_000 : 12_500;
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 s = 0; s < budget; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            uint256 drop = uint256(s) * 8 / 10;
            cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.seed = seedBase + s * 137;
            cfg.alphaPpm = alpha;
            uint256 g0 = gasleft();
            engine.runRace(address(this), ids, track, cfg);
            uint256 used = g0 - gasleft();
            if (s == 0) gasFirst = used;
            if (s == budget - 1) gasLast = used;
        }
    }

    /// MLP at the full reference budget (560) — tabular's known-converging
    /// schedule length, in case 250 is simply too short for the approximator.
    function test_kind2_mlp_b560() public {
        uint256 id = 9560;
        engine.setBrainKind(id, 2, 77);
        this.trainBrainN(id, 11_000, 560);
        (uint32 mx10, uint16 ming,) = this.measure(id);
        console2.log("NNPAR b560 mlp mx10/ming", mx10, ming);
        _logQRows(id);
    }

    /// Skill under race conditions: mean steps over k solo races at eps 4
    /// (DNF = 100), x10. Plus min greedy steps (999 = greedy never finishes).
    function measure(uint256 id) external returns (uint32 mx10, uint16 ming, uint256 gasEval) {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        uint32 total;
        for (uint32 r = 0; r < EVAL_K; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](1);
            cfg.raceEps[0] = 4;
            cfg.seed = 90_000 + r * 977;
            uint256 g0 = gasleft();
            (, bool fin, uint16 steps) = engine.runRace(address(this), ids, track, cfg);
            if (r == 0) gasEval = g0 - gasleft();
            total += fin ? steps : DNF_STEPS;
        }
        mx10 = total * 10 / EVAL_K;
        ming = 999;
        for (uint32 r = 0; r < 5; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](1); // eps 0 = pure best-action
            cfg.seed = 70_000 + r * 977;
            (, bool fin, uint16 steps) = engine.runRace(address(this), ids, track, cfg);
            if (fin && steps < ming) ming = steps;
        }
    }

    // ---- one run per kind --------------------------------------------------

    function _runKind(uint8 kind) internal {
        _runKindB(kind, BUDGET);
    }

    function _runKindB(uint8 kind, uint16 budget) internal {
        uint32 sumMx10;
        uint8 duds;
        for (uint8 s = 0; s < SEEDS; s++) {
            uint256 id = uint256(kind) * 1000 + uint256(budget) * 10 + s + 1;
            uint32 seedBase = 11_000 + uint32(s) * 7919;
            if (kind != 0) engine.setBrainKind(id, kind, seedBase);
            (uint256 gasFirst, uint256 gasLast) = this.trainBrainN(id, seedBase, budget);
            (uint32 mx10, uint16 ming, uint256 gasEval) = this.measure(id);
            sumMx10 += mx10;
            if (ming == 999) duds++;
            console2.log(string.concat("NNPAR kind=", vm.toString(kind), " seed=", vm.toString(s)));
            console2.log("  mx10", mx10);
            console2.log("  ming", ming);
            console2.log("  gas first/last/eval", gasFirst, gasLast, gasEval);
        }
        console2.log(string.concat("NNPAR SUMMARY kind=", vm.toString(kind)));
        console2.log("  avg mx10", sumMx10 / SEEDS);
        console2.log("  duds", duds, "of", SEEDS);
        assertGt(sumMx10, 0, "apparatus: no races ran");
    }

    /// Diagnostic: does MLP training move weights, and in the right direction?
    function test_diag_mlp() public {
        uint256 id = 9001;
        engine.setBrainKind(id, 2, 42);
        (, uint256[] memory w0) = engine.getNNBrain(id);
        _logPolicy(id, "pre ");
        this.trainBrain(id, 11_000);
        (, uint256[] memory w1) = engine.getNNBrain(id);
        uint256 changed;
        for (uint256 i; i < w0.length; i++) {
            if (w0[i] != w1[i]) changed++;
        }
        console2.log("DIAG changed words", changed, "of", w0.length);
        _logPolicy(id, "post");
        _logQRows(id);
    }

    /// Probe canonical observations: "Finish in dir X, Normal elsewhere" and
    /// "Wall in dir X, Normal elsewhere". A sane policy ranks the Finish dir
    /// top and the Wall dir bottom.
    function _logQRows(uint256 id) internal view {
        string[4] memory dirName = ["U", "D", "L", "R"];
        for (uint256 d; d < 4; d++) {
            uint32 finishHash = 0x4444 & ~(uint32(0xF) << uint32(d * 4)) | (uint32(3) << uint32(d * 4));
            console2.log(string.concat("DIAG finish-", dirName[d], " ", _rowStr(engine.nnQRow(id, finishHash))));
        }
        console2.log(string.concat("DIAG wall-U    ", _rowStr(engine.nnQRow(id, 0x4440))));
    }

    /// Print the greedy action for "Finish in direction d, Normal elsewhere"
    /// via a 1-tick probe: place observations by racing 1 tick isn't possible
    /// externally, so approximate by dumping raw q-rows from a solo race's
    /// replay behavior: run 3 greedy races and log finish/steps.
    function _logPolicy(uint256 id, string memory tag) internal {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 r = 0; r < 3; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](1);
            cfg.seed = 50_000 + r * 977;
            (, bool fin, uint16 steps) = engine.runRace(address(this), ids, track, cfg);
            console2.log(string.concat("DIAG ", tag, " greedy fin/steps"), fin, steps);
        }
    }

    /// Discriminator: ROOKIE (trivial track). If the MLP can't learn this,
    /// the TD kernel is broken; if it can, LEGEND's failure is task
    /// difficulty (deadly-triad instability on mazes), not correctness.
    /// Also probes a properly small alpha for shared-weight TD.
    function test_mlp_rookie() public {
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        uint256 rookie = tm.addTrack(w, h, tiles);
        for (uint256 v; v < 2; v++) {
            uint32 alpha = v == 0 ? 100_000 : 12_500;
            uint256 id = 9600 + v;
            engine.setBrainKind(id, 2, 55);
            uint256[] memory ids = new uint256[](1);
            ids[0] = id;
            for (uint32 s = 0; s < 400; s++) {
                QRaceEngine.RaceCfg memory cfg;
                cfg.training = true;
                uint256 drop = uint256(s) * 8 / 10;
                cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
                cfg.decay = true;
                cfg.raceEps = new uint8[](0);
                cfg.seed = 11_000 + s * 137;
                cfg.alphaPpm = alpha;
                engine.runRace(address(this), ids, rookie, cfg);
            }
            uint16 ming = 999;
            for (uint32 r = 0; r < 5; r++) {
                QRaceEngine.RaceCfg memory cfg;
                cfg.raceEps = new uint8[](1);
                cfg.seed = 70_000 + r * 977;
                (, bool fin, uint16 steps) = engine.runRace(address(this), ids, rookie, cfg);
                if (fin && steps < ming) ming = steps;
            }
            console2.log("DIAG rookie alpha/ming", alpha, ming);
        }
    }

    function _rowStr(int8[4] memory q) internal pure returns (string memory) {
        return string.concat(
            "q U/D/L/R = ",
            vm.toString(int256(q[0])), " / ",
            vm.toString(int256(q[1])), " / ",
            vm.toString(int256(q[2])), " / ",
            vm.toString(int256(q[3]))
        );
    }

    function test_kind0_tabular() public {
        _runKind(0);
    }

    /// The reference-budget (560) sweeps — the actual v1 parity gate.
    function test_kind0_tabular560() public {
        _runKindB(0, 560);
    }

    function test_kind2_mlp560() public {
        _runKindB(2, 560);
    }

    /// Tier A delta: same MLP protocol with nnExtInputs on (tile-speed +
    /// own-speed columns active) — compare against test_kind2_mlp560.
    function test_kind2_mlp560_tierA() public {
        uint32 sumMx10;
        uint8 duds;
        for (uint8 s = 0; s < SEEDS; s++) {
            uint256 id = 77_000 + s;
            uint32 seedBase = 11_000 + uint32(s) * 7919;
            engine.setBrainKind(id, 2, seedBase);
            this.trainExt(id, seedBase, 560);
            (uint32 mx10, uint16 ming) = this.measureExt(id);
            sumMx10 += mx10;
            if (ming == 999) duds++;
            console2.log("NNPAR tierA seed", s);
            console2.log("  mx10", mx10);
            console2.log("  ming", ming);
        }
        console2.log("NNPAR SUMMARY tierA avg mx10", sumMx10 / SEEDS);
        console2.log("  duds", duds, "of", SEEDS);
    }

    function trainExt(uint256 id, uint32 seedBase, uint16 budget) external {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 s = 0; s < budget; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            uint256 drop = uint256(s) * 8 / 10;
            cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.seed = seedBase + s * 137;
            cfg.alphaPpm = 12_500;
            cfg.nnExtInputs = true;
            engine.runRace(address(this), ids, track, cfg);
        }
    }

    function measureExt(uint256 id) external returns (uint32 mx10, uint16 ming) {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        uint32 total;
        for (uint32 r = 0; r < EVAL_K; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](1);
            cfg.raceEps[0] = 4;
            cfg.seed = 90_000 + r * 977;
            cfg.nnExtInputs = true;
            (, bool fin, uint16 steps) = engine.runRace(address(this), ids, track, cfg);
            total += fin ? steps : DNF_STEPS;
        }
        mx10 = total * 10 / EVAL_K;
        ming = 999;
        for (uint32 r = 0; r < 5; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](1);
            cfg.seed = 70_000 + r * 977;
            cfg.nnExtInputs = true;
            (, bool fin, uint16 steps) = engine.runRace(address(this), ids, track, cfg);
            if (fin && steps < ming) ming = steps;
        }
    }

    function test_kind1_linear() public {
        _runKind(1);
    }

    function test_kind2_mlp() public {
        _runKind(2);
    }
}
