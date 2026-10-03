// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// VERB-HEAD LEARNING regression (research/campaign-trials.md §22, 2026-10-03).
//
// A real W1-certified NN (test/fixtures/verb-learning-nn.json: the W1b twin
// path, calibration line 0 seed 6 — a parent the shipped W3 could NOT raise in
// 8 lives) is budded and promoted exactly as WorldCampaign does
// (CampaignLib.bud + promoteHeads to kind 3), then trained on the R0
// corridors with CampaignLib.trainCfg and the world's head-only mask. The
// expected outcomes are the byte-exact JS twin's (demo/engine.js, scratch
// vl/regr.js); the previous learner is recorded next to each:
//   - W3 R0 hurdle, mask 0x100, 48 races -> greedy FINISHES in 4 ticks
//     (previous learner: DNF at 48 races, and at every 16-race checkpoint up
//     to 144 — the JUMP target was capped by the frozen, aliased landing value)
//     — the LOWER-BOUND JUMP TARGET (QBrainLib.trainStepMLP9 `ret`).
//   - W4 R0 crate, mask 0x0F0: the fire columns are NOT lower-bounded, so the
//     twin's run is the previous learner's (DNF at 16 races, 5 ticks at 32).
//   - plain-track driving of the trained bud is unchanged (movement heads
//     byte-exact through masked JUMP + fire training).

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {CampaignLib} from "../src/CampaignLib.sol";
import {WorldRegistry} from "../src/WorldRegistry.sol";
import {TrackData} from "../script/TrackData.sol";

contract VerbLearningTest is Test {
    TrackManager tm;
    QRaceEngine engine;

    uint256 constant PARENT = 0xA11CE;
    uint256 constant CHILD = 0xB0D;
    uint32 constant SEED = 7;
    uint32 constant WALK = 12345;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
        string memory json = vm.readFile("test/fixtures/verb-learning-nn.json");
        string[] memory raw = vm.parseJsonStringArray(json, ".words");
        uint256[] memory words = new uint256[](raw.length);
        for (uint256 i; i < raw.length; i++) words[i] = vm.parseUint(raw[i]);
        engine.setBrainKind(PARENT, 2, 1);
        engine.setNNBrainWeights(PARENT, words);
    }

    /// WorldBuilder._buildR0Hurdle / _buildR0Crate: a 7x8 corridor, the verb
    /// tile (0xE0 hurdle row / 0xF0 crate) two cells from the start.
    function _r0(bool hurdle) internal returns (uint256) {
        bytes memory t = new bytes(56);
        for (uint256 i; i < 56; i++) t[i] = bytes1(uint8(0x01));
        t[1 * 7 + 3] = bytes1(uint8(0x18));
        t[2 * 7 + 3] = bytes1(uint8(0x10));
        if (hurdle) {
            t[3 * 7 + 2] = bytes1(uint8(0xE0));
            t[3 * 7 + 3] = bytes1(uint8(0xE0));
            t[3 * 7 + 4] = bytes1(uint8(0xE0));
        } else {
            t[3 * 7 + 3] = bytes1(uint8(0xF0));
        }
        t[4 * 7 + 3] = bytes1(uint8(0x10));
        t[5 * 7 + 3] = bytes1(uint8(0x10));
        t[6 * 7 + 3] = bytes1(uint8(0x14));
        return tm.addTrack(7, 8, t);
    }

    /// WorldCampaign._bud for a verb world: CampaignLib.bud then promoteHeads.
    function _bud() internal {
        CampaignLib.bud(engine, PARENT, CHILD, SEED);
        engine.promoteHeads(CHILD, CHILD, 3, SEED);
    }

    function _train(uint256 trk, uint16 mask, uint32 n) internal {
        uint256[] memory ids = new uint256[](1);
        ids[0] = CHILD;
        WorldRegistry.ModeSpec memory none;
        for (uint32 life; life < n; life++) {
            QRaceEngine.RaceCfg memory cfg = CampaignLib.trainCfg(life, WALK, 3, none);
            cfg.nnTrainMask = mask;
            engine.runRace(address(this), ids, trk, cfg);
        }
    }

    function _greedy(uint256 id, uint256 trk, uint16 maxTicks) internal returns (bool fin, uint16 steps) {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        QRaceEngine.RaceCfg memory cfg;
        cfg.raceEps = new uint8[](1);
        cfg.maxTicks = maxTicks;
        cfg.nnExtInputs = true;
        cfg.seed = 99;
        (, fin, steps) = engine.runRace(address(this), ids, trk, cfg);
    }

    function test_lower_bound_jump_target_learns_the_hurdle() public {
        uint256 trk = _r0(true);
        _bud();
        _train(trk, 0x100, 48);
        (bool fin, uint16 steps) = _greedy(CHILD, trk, 40);
        assertTrue(fin, "W3 R0: the promoted bud jumps and finishes after 48 masked races (twin)");
        assertEq(steps, 4, "twin: 4 ticks (start, jump, 2 moves)");
    }

    function test_fire_columns_keep_the_td_target() public {
        uint256 trk = _r0(false);
        _bud();
        _train(trk, 0x0F0, 16);
        (bool fin,) = _greedy(CHILD, trk, 40);
        assertFalse(fin, "twin (= the previous learner here): DNF after 16 masked races");
        _train2(trk, 0x0F0, 16, 16);
        uint16 steps;
        (fin, steps) = _greedy(CHILD, trk, 40);
        assertTrue(fin, "twin: finishes after 32 masked races");
        assertEq(steps, 5, "twin: 5 ticks");
    }

    /// _train continuing the lifetime race index from `from`.
    function _train2(uint256 trk, uint16 mask, uint32 from, uint32 n) internal {
        uint256[] memory ids = new uint256[](1);
        ids[0] = CHILD;
        WorldRegistry.ModeSpec memory none;
        for (uint32 life = from; life < from + n; life++) {
            QRaceEngine.RaceCfg memory cfg = CampaignLib.trainCfg(life, WALK, 3, none);
            cfg.nnTrainMask = mask;
            engine.runRace(address(this), ids, trk, cfg);
        }
    }

    /// Movement heads stay byte-exact through masked verb training: on ROOKIE
    /// (no hurdle, no crate) the trained kind-3 bud replays its untrained
    /// promoted twin tick for tick.
    function test_movement_byte_exact_after_verb_training() public {
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        uint256 rookie = tm.addTrack(w, h, tiles);
        uint256 twin = 0xC0DE;
        CampaignLib.bud(engine, PARENT, twin, SEED);
        engine.promoteHeads(twin, twin, 3, SEED);
        _bud();
        _train(_r0(true), 0x100, 48);
        _train(_r0(false), 0x0F0, 48);
        (bool f1, uint16 s1) = _greedy(CHILD, rookie, 0);
        bytes32 h1 = _lastHash();
        (bool f2, uint16 s2) = _greedy(twin, rookie, 0);
        bytes32 h2 = _lastHash();
        assertEq(f1, f2);
        assertEq(s1, s2);
        assertEq(h1, h2, "plain-track replay identical: movement heads untouched");
    }

    function _lastHash() internal view returns (bytes32 rh) {
        (,,,,, rh,,,) = engine.getLastRace(address(this));
    }
}
