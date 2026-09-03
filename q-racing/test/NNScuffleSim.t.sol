// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// NN OPPONENT-SENSE SIMULATION — research harness, not a regression test.
//
// Tier C of the neural-brain staging: D12 measured that tabular opponent
// PRESENCE sense is a rivalry-only feature — within-pair sparring 87.7% but
// strangers 53.9%, BELOW the 65.7% sense-off baseline (state bloat with no
// transferable signal). The NN hypothesis: opponent BEHAVIOR features
// (speed buckets, Tier C columns 56-71) + function approximation should
// generalize where tabular presence-memorization could not.
//
// Reduced-scale probe (one heavy job): pairs co-train on TWINSTART with
// sense on vs off; eval within-pair and vs strangers.
//   Run: FOUNDRY_PROFILE=sims forge test --match-contract NNScuffleSim -vv

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {TrackData} from "../script/TrackData.sol";

contract NNScuffleSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256 track;

    uint16 constant BUDGET = 250;
    uint8 constant EVALS = 20;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.TWINSTART();
        track = tm.addTrack(w, h, tiles);
    }

    function coTrain(uint256 a, uint256 b, uint32 seedBase, bool sense) external {
        uint256[] memory ids = new uint256[](2);
        ids[0] = a;
        ids[1] = b;
        for (uint32 s = 0; s < BUDGET; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            uint256 drop = uint256(s) * 8 / 10;
            cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.seed = seedBase + s * 137;
            cfg.alphaPpm = 12_500;
            cfg.opponentSense = sense;
            cfg.nnExtInputs = sense; // Tier C columns ride the ext word
            engine.runRace(address(this), ids, track, cfg);
        }
    }

    /// Head-to-head eval: returns wins for `a` (rank 0) out of EVALS.
    function duel(uint256 a, uint256 b, bool sense) external returns (uint8 wins) {
        uint256[] memory ids = new uint256[](2);
        ids[0] = a;
        ids[1] = b;
        for (uint32 r = 0; r < EVALS; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](2);
            cfg.raceEps[0] = 4;
            cfg.raceEps[1] = 4;
            cfg.seed = 40_000 + r * 977;
            cfg.opponentSense = sense;
            cfg.nnExtInputs = sense;
            (uint8 rank,,) = engine.runRace(address(this), ids, track, cfg);
            if (rank == 0) wins++;
        }
    }

    function test_tierC_probe() public {
        _probe(1, 20_000, 30_000);
    }

    /// Same protocol, disjoint seeds — convergence-variance check.
    function test_tierC_probe2() public {
        _probe(11, 60_000, 70_000);
    }

    function _probe(uint32 seed0, uint32 baseA, uint32 baseB) internal {
        // sense-ON pairs
        engine.setBrainKind(101, 2, seed0);
        engine.setBrainKind(102, 2, seed0 + 1);
        engine.setBrainKind(103, 2, seed0 + 2);
        engine.setBrainKind(104, 2, seed0 + 3);
        this.coTrain(101, 102, baseA, true);
        this.coTrain(103, 104, baseB, true);

        // sense-OFF pairs (baseline)
        engine.setBrainKind(201, 2, seed0 + 4);
        engine.setBrainKind(202, 2, seed0 + 5);
        engine.setBrainKind(203, 2, seed0 + 6);
        engine.setBrainKind(204, 2, seed0 + 7);
        this.coTrain(201, 202, baseA, false);
        this.coTrain(203, 204, baseB, false);

        console2.log("TIERC within-pair   sense-on  wins/20", this.duel(101, 102, true));
        console2.log("TIERC stranger      sense-on  wins/20", this.duel(101, 103, true));
        console2.log("TIERC within-pair   sense-off wins/20", this.duel(201, 202, false));
        console2.log("TIERC stranger      sense-off wins/20", this.duel(201, 203, false));
        // also cross-condition: does the sensing brain beat the blind one?
        console2.log("TIERC sense-on vs sense-off wins/20", this.duel(101, 201, true));
    }
}
