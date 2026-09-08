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

    /// Wide-pool dud-rate gate (NN-first promotion gate #2,
    /// research/neural-brain-v1.md): 20 seeds per kind at the reference
    /// budget 560. Run ONE kind per invocation (heavy — ~30 min each):
    ///   FOUNDRY_PROFILE=sims forge test --match-test test_pool_tabular -vv
    ///   FOUNDRY_PROFILE=sims forge test --match-test test_pool_mlp -vv
    function test_pool_tabular() public {
        _runPool(0);
    }

    function test_pool_mlp() public {
        _runPool(2);
    }

    function _runPool(uint8 kind) internal {
        uint8 duds;
        uint32 sumMx10;
        for (uint8 s = 0; s < 20; s++) {
            uint256 id = 50_000 + uint256(kind) * 1000 + s;
            uint32 seedBase = 11_000 + uint32(s) * 7919; // seeds 0-3 = earlier cohort
            if (kind != 0) engine.setBrainKind(id, kind, seedBase);
            this.trainBrainN(id, seedBase, 560);
            (uint32 mx10, uint16 ming,) = this.measure(id);
            sumMx10 += mx10;
            if (ming == 999) duds++;
            console2.log(string.concat("POOL kind=", vm.toString(kind), " seed=", vm.toString(s)));
            console2.log("  mx10/ming", mx10, ming);
        }
        console2.log(string.concat("POOL SUMMARY kind=", vm.toString(kind)));
        console2.log("  duds of 20", duds);
        console2.log("  avg mx10", sumMx10 / 20);
        assertGt(sumMx10, 0, "apparatus: no races ran");
    }

    // ---- optimization round (gate #2 retry ladder, neural-brain-v1.md) ----
    // OPT A: mint-time init screening — rookie probation (60 races) with up
    //        to 2 re-imprints on greedy-DNF, then the full LEGEND budget.
    //        Note this is accidentally also curriculum (rookie -> LEGEND).
    // OPT B: decaying alpha 25_000 -> 6_250 across the budget (hot early to
    //        restructure layer 1, cold late for stability).
    // OPT C: NN-tuned exploration — eps flat 90 for 200 races, then linear
    //        down to 15 at 560 (the tabular walk reaches 15 by race ~94).
    // Run in parallel, one process each:
    //   FOUNDRY_PROFILE=sims forge test --match-test test_opt_a_screenedInit -vv
    //   FOUNDRY_PROFILE=sims forge test --match-test test_opt_b_alphaDecay -vv
    //   FOUNDRY_PROFILE=sims forge test --match-test test_opt_c_longExplore -vv

    function test_opt_a_screenedInit() public {
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        uint256 rookie = tm.addTrack(w, h, tiles);
        uint8 duds;
        uint32 sum;
        uint32 rerolls;
        for (uint8 s = 0; s < 20; s++) {
            uint32 base = 11_000 + uint32(s) * 7919;
            uint256 id = 60_000 + s;
            uint8 roll;
            for (roll = 0; roll < 3; roll++) {
                engine.setBrainKind(id, 2, base + uint32(roll) * 101); // re-imprint
                this.trainOn(id, rookie, base, 60, 0);
                if (this.greedyFinishes(id, rookie)) break;
            }
            rerolls += roll;
            this.trainBrainN(id, base, 560);
            (uint32 mx10, uint16 ming,) = this.measure(id);
            sum += mx10;
            if (ming == 999) duds++;
            console2.log("OPTA seed", s);
            console2.log("  mx10/ming/rolls", mx10, ming, roll);
        }
        console2.log("OPTA SUMMARY duds/20", duds);
        console2.log("  avg mx10", sum / 20);
        console2.log("  total rerolls", rerolls);
    }

    function test_opt_b_alphaDecay() public {
        _runOptPool(1, 61_000, "OPTB");
    }

    function test_opt_c_longExplore() public {
        _runOptPool(2, 62_000, "OPTC");
    }

    // OPT E/F: the budget axis (ladder diagnosis: int8 shared-weight TD
    // learns ~4-8x slower than tabular; 560 is a tabular-sized budget).
    //   FOUNDRY_PROFILE=sims forge test --match-test test_opt_e_budget2000 -vv
    //   FOUNDRY_PROFILE=sims forge test --match-test test_opt_f_budget2000decay -vv
    function test_opt_e_budget2000() public {
        _runOptPoolB(0, 63_000, "OPTE", 2000);
    }

    function test_opt_f_budget2000decay() public {
        _runOptPoolB(1, 64_000, "OPTF", 2000);
    }

    function _runOptPool(uint8 mode, uint256 idBase, string memory tag) internal {
        _runOptPoolB(mode, idBase, tag, 560);
    }

    function _runOptPoolB(uint8 mode, uint256 idBase, string memory tag, uint16 budget) internal {
        uint8 duds;
        uint32 sum;
        for (uint8 s = 0; s < 20; s++) {
            uint32 base = 11_000 + uint32(s) * 7919;
            uint256 id = idBase + s;
            engine.setBrainKind(id, 2, base);
            this.trainOn(id, track, base, budget, mode);
            (uint32 mx10, uint16 ming,) = this.measure(id);
            sum += mx10;
            if (ming == 999) duds++;
            console2.log(string.concat(tag, " seed=", vm.toString(s)));
            console2.log("  mx10/ming", mx10, ming);
        }
        console2.log(string.concat(tag, " SUMMARY duds/20"), duds);
        console2.log("  avg mx10", sum / 20);
        assertGt(sum, 0, "apparatus");
    }

    /// Tabular at MAX tutor (alpha 200_000 — PocketGP ALPHA_PPM top level):
    /// the true gate bar is best-conditions tabular, not untutored tabular.
    ///   FOUNDRY_PROFILE=sims forge test --match-test test_pool_tabular_tutored -vv
    function test_pool_tabular_tutored() public {
        uint8 duds;
        uint32 sum;
        for (uint8 s = 0; s < 20; s++) {
            uint32 base = 11_000 + uint32(s) * 7919;
            uint256 id = 65_000 + s; // kind 0 (tabular) by default
            this.trainOn(id, track, base, 560, 3);
            (uint32 mx10, uint16 ming,) = this.measure(id);
            sum += mx10;
            if (ming == 999) duds++;
            console2.log("TUTOR seed", s);
            console2.log("  mx10/ming", mx10, ming);
        }
        console2.log("TUTOR SUMMARY duds/20", duds);
        console2.log("  avg mx10", sum / 20);
        assertGt(sum, 0, "apparatus");
    }

    /// OPT G: early stopping — OPT E proved continued training DESTROYS a
    /// converged NN brain (seed 7: converged at 560, dud by 2000, identical
    /// prefix). So: train in 40-race chunks, probe greedy finish after each,
    /// STOP on pass (cap 2000). Measures P(ever good) instead of P(good at
    /// exactly race N) — the checkpoint mechanic as a training protocol.
    ///   FOUNDRY_PROFILE=sims forge test --match-test test_opt_g_earlyStop -vv
    function test_opt_g_earlyStop() public {
        uint8 duds;
        uint32 sum;
        uint32 stopSum;
        for (uint8 s = 0; s < 20; s++) {
            uint32 base = 11_000 + uint32(s) * 7919;
            uint256 id = 66_000 + s;
            engine.setBrainKind(id, 2, base);
            uint16 stopped = 2000;
            for (uint16 c = 0; c < 50; c++) {
                this.trainChunk(id, base, c * 40, 40);
                if (this.greedyFinishes(id, track)) {
                    stopped = (c + 1) * 40;
                    break;
                }
            }
            (uint32 mx10, uint16 ming,) = this.measure(id);
            sum += mx10;
            stopSum += stopped;
            if (ming == 999) duds++;
            console2.log("OPTG seed", s);
            console2.log("  mx10/ming/stopped", mx10, ming, stopped);
        }
        console2.log("OPTG SUMMARY duds/20", duds);
        console2.log("  avg mx10", sum / 20);
        console2.log("  avg stop race", stopSum / 20);
        assertGt(sum, 0, "apparatus");
    }

    // OPT H/I: Q8.8 + LOWERED ALPHA (finding #11: raw Q8.8 regressed OPT-G
    // 0/20 -> 8/20 duds — the int8 zero-floor was a load-bearing noise gate;
    // unfrozen micro-updates random-walk the weights. At Q8.8, alpha can
    // finally drop below the old floor without zeroing learning; SGD SNR
    // improves as alpha falls, at the price of a longer clock (cap raised
    // proportionally for OPT I).
    //   FOUNDRY_PROFILE=sims forge test --match-test test_opt_h_a6250 -vv
    //   FOUNDRY_PROFILE=sims forge test --match-test test_opt_i_a3125 -vv
    function test_opt_h_a6250() public {
        _earlyStopPool(6_250, 2000, 67_000, "OPTH");
    }

    function test_opt_i_a3125() public {
        _earlyStopPool(3_125, 4000, 68_000, "OPTI");
    }

    function _earlyStopPool(uint32 alpha, uint16 cap, uint256 idBase, string memory tag) internal {
        uint8 duds;
        uint32 sum;
        uint32 stopSum;
        for (uint8 s = 0; s < 20; s++) {
            uint32 base = 11_000 + uint32(s) * 7919;
            uint256 id = idBase + s;
            engine.setBrainKind(id, 2, base);
            uint16 stopped = cap;
            for (uint16 c = 0; c < cap / 40; c++) {
                this.trainChunkA(id, base, uint32(c) * 40, 40, alpha);
                if (this.greedyFinishes(id, track)) {
                    stopped = (c + 1) * 40;
                    break;
                }
            }
            (uint32 mx10, uint16 ming,) = this.measure(id);
            sum += mx10;
            stopSum += stopped;
            if (ming == 999) duds++;
            console2.log(string.concat(tag, " seed=", vm.toString(s)));
            console2.log("  mx10/ming/stopped", mx10, ming, stopped);
        }
        console2.log(string.concat(tag, " SUMMARY duds/20"), duds);
        console2.log("  avg mx10", sum / 20);
        console2.log("  avg stop race", stopSum / 20);
        assertGt(sum, 0, "apparatus");
    }

    function trainChunkA(uint256 id, uint32 seedBase, uint32 s0, uint32 n, uint32 alpha) external {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 s = s0; s < s0 + n; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            uint256 drop = uint256(s) * 8 / 10;
            cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.seed = seedBase + s * 137;
            cfg.alphaPpm = alpha;
            engine.runRace(address(this), ids, track, cfg);
        }
    }

    /// Chunk trainer continuing the same walk/schedule from race offset s0.
    function trainChunk(uint256 id, uint32 seedBase, uint32 s0, uint32 n) external {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 s = s0; s < s0 + n; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            uint256 drop = uint256(s) * 8 / 10;
            cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.seed = seedBase + s * 137;
            cfg.alphaPpm = 12_500;
            engine.runRace(address(this), ids, track, cfg);
        }
    }

    /// Generalized trainer: any track, schedule mode 0 = reference,
    /// 1 = alpha decay, 2 = long-explore eps, 3 = tabular max tutor.
    function trainOn(uint256 id, uint256 trk, uint32 seedBase, uint16 budget, uint8 mode) external {
        uint32 alpha0 = engine.brainKind(id) == 0 ? 100_000 : 12_500;
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 s = 0; s < budget; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            if (mode == 2) {
                cfg.epsPct = s < 200 ? 90 : uint8(90 - (uint256(s) - 200) * 75 / 360);
            } else {
                uint256 drop = uint256(s) * 8 / 10;
                cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            }
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.seed = seedBase + s * 137;
            if (mode == 1) {
                cfg.alphaPpm = uint32(25_000 - (uint256(s) * (25_000 - 6_250)) / budget);
            } else if (mode == 3) {
                cfg.alphaPpm = 200_000; // ALPHA_PPM[3], maxed tutor
            } else {
                cfg.alphaPpm = alpha0;
            }
            engine.runRace(address(this), ids, trk, cfg);
        }
    }

    /// Screening probe: does greedy finish this track within 3 seeds?
    function greedyFinishes(uint256 id, uint256 trk) external returns (bool ok) {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 r = 0; r < 3; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](1);
            cfg.seed = 70_000 + r * 977;
            (, bool fin,) = engine.runRace(address(this), ids, trk, cfg);
            if (fin) return true;
        }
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
