// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {QRaceRunner} from "../src/QRaceRunner.sol";
import {TrackData} from "../script/TrackData.sol";

/// RESUMABLE races (QRaceEngine.beginRace / stepRace / finishRace): for the
/// same inputs, chunked settlement must be BIT-IDENTICAL to one-shot runRace —
/// return tuple, the RaceReplay event (every byte), the LastRace record and
/// per-mode readouts, and every brain write (duel learning + records) —
/// across chunk sizes 1, 7 and all-at-once. Also measures the per-step gas of
/// an 8-NN-car race on the GOOWEAVE 8-pet venue geometry.
contract ResumableRaceTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    address constant PLAYER = address(0xB0B);

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
    }

    // ------------------------------------------------------------ fixtures
    function _ch(bytes1 c) internal pure returns (uint8 v) {
        if (c == "#") v = 0x11; else if (c == ".") v = 0x10;
        else if (c == "S") v = 0x18; else if (c == "F") v = 0x14;
        else if (c == "g") v = 0x12; else if (c == "p") v = 0x00;
        else if (c == "C") v = 0xF0; else if (c == "D") v = 0xD0;
        else revert("bad char");
    }

    function _track(uint8 w, string[] memory r) internal returns (uint256) {
        uint8 h = uint8(r.length);
        bytes memory t = new bytes(uint256(w) * h);
        for (uint256 y; y < h; y++) {
            bytes memory b = bytes(r[y]);
            for (uint256 x; x < w; x++) t[y * w + x] = bytes1(_ch(b[x]));
        }
        return tm.addTrack(w, h, t);
    }

    function _gooweave() internal returns (uint256) {
        string[] memory r = new string[](15);
        r[0]  = "#################";
        r[1]  = "#.S.#.S.#.S.#.S.#";
        r[2]  = "#.g.#.g.#.g.#.g.#";
        r[3]  = "#.g.#.g.#.g.#.g.#";
        r[4]  = "#.g.#.g.#.g.#.g.#";
        r[5]  = "#.g.#.g.#.g.#.g.#";
        r[6]  = "#...............#";
        r[7]  = "#FFFFFFFFFFFFFFF#";
        r[8]  = "#ppppppppppppppp#";
        r[9]  = "#pgp#pgp#pgp#pgp#";
        r[10] = "#pgp#pgp#pgp#pgp#";
        r[11] = "#pgp#pgp#pgp#pgp#";
        r[12] = "#pgp#pgp#pgp#pgp#";
        r[13] = "#pSp#pSp#pSp#pSp#";
        r[14] = "#################";
        return _track(17, r);
    }

    /// crates + harvest plots: exercises every persisted overlay
    function _farm() internal returns (uint256) {
        string[] memory r = new string[](6);
        r[0] = "#######";
        r[1] = "#S.D.S#";
        r[2] = "#D.C.D#";
        r[3] = "#..D..#";
        r[4] = "#.DFD.#";
        r[5] = "#######";
        return _track(7, r);
    }

    function _ids(uint256 n, uint256 salt) internal pure returns (uint256[] memory ids) {
        ids = new uint256[](n);
        for (uint256 i; i < n; i++) ids[i] = uint256(keccak256(abi.encode("resume", salt, i)));
    }

    // ------------------------------------------------------------ recorder
    struct Out {
        uint8 rank;
        bool fin;
        uint16 steps;
        bytes32 replay;   // full RaceReplay log data + topics
        bytes32 lastRace; // getLastRace + every readout
        bytes32 brains;   // every car's brain + duel brain + record
    }

    function _brains(uint256[] memory ids) internal view returns (bytes32 h) {
        for (uint256 i; i < ids.length; i++) {
            (uint32[] memory hs, uint32[] memory qs) = engine.getBrain(ids[i]);
            (int8[3][4] memory rt, uint32 w, uint32 l, uint32 d) = engine.getRpsBrain(ids[i]);
            (int8[8][9] memory bt,,,) = engine.getBlotBrain(ids[i]);
            (uint8 k, uint256[] memory ws) = engine.getNNBrain(ids[i]);
            h = keccak256(abi.encode(h, hs, qs, rt, w, l, d, bt, k, ws));
        }
    }

    function _lastRace() internal view returns (bytes32) {
        (uint8 a, bool b, uint16 c, uint8 d, uint8 e, bytes32 f, bytes memory g, uint16[] memory h, bytes memory i) =
            engine.getLastRace(PLAYER);
        (uint16[] memory hits, bytes memory alive, uint16[] memory outT) = engine.getLastRaceDm(PLAYER);
        (uint16[] memory pk, uint16[] memory dv) = engine.getLastRaceCarry(PLAYER);
        return keccak256(abi.encode(
            keccak256(abi.encode(a, b, c, d, e, f, g, h, i)),
            keccak256(abi.encode(hits, alive, outT, pk, dv)),
            keccak256(abi.encode(
                engine.getLastRaceHarvest(PLAYER), engine.getLastRaceRams(PLAYER), engine.getLastRaceDrafts(PLAYER)
            ))
        ));
    }

    function _replay(Vm.Log[] memory logs) internal view returns (bytes32 h) {
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(engine)) continue;
            h = keccak256(abi.encode(h, logs[i].topics, logs[i].data));
        }
    }

    /// chunk == 0: one-shot runRace; else begin/step(chunk)*/finish
    function _race(uint256[] memory ids, uint256 trk, QRaceEngine.RaceCfg memory cfg, uint16 chunk)
        internal returns (Out memory o, uint256 maxStepGas, uint256 steps)
    {
        vm.recordLogs();
        if (chunk == 0) {
            (o.rank, o.fin, o.steps) = engine.runRace(PLAYER, ids, trk, cfg);
        } else {
            uint256 id = engine.beginRace(PLAYER, ids, trk, cfg);
            bool done;
            while (!done) {
                uint256 g = gasleft();
                done = engine.stepRace(id, chunk);
                g -= gasleft();
                if (g > maxStepGas) maxStepGas = g;
                steps++;
            }
            uint256 g2 = gasleft();
            (o.rank, o.fin, o.steps) = engine.finishRace(id);
            g2 -= gasleft();
            if (g2 > maxStepGas) maxStepGas = g2;
        }
        o.replay = _replay(vm.getRecordedLogs());
        o.lastRace = _lastRace();
        o.brains = _brains(ids);
    }

    function _assertSame(Out memory a, Out memory b, string memory what) internal pure {
        assertEq(a.rank, b.rank, string.concat(what, ": rank"));
        assertEq(a.fin, b.fin, string.concat(what, ": finished"));
        assertEq(a.steps, b.steps, string.concat(what, ": steps"));
        assertEq(a.replay, b.replay, string.concat(what, ": RaceReplay bytes"));
        assertEq(a.lastRace, b.lastRace, string.concat(what, ": LastRace/readouts"));
        assertEq(a.brains, b.brains, string.concat(what, ": brain writes"));
    }

    /// one-shot vs chunks 1, 7, all-at-once — each from the same pre-state
    function _equivalence(uint256[] memory ids, uint256 trk, QRaceEngine.RaceCfg memory cfg) internal {
        uint256 snap = vm.snapshotState();
        (Out memory ref,,) = _race(ids, trk, cfg, 0);
        uint16[3] memory chunks = [uint16(1), 7, 1000];
        for (uint256 c; c < 3; c++) {
            vm.revertToState(snap);
            (Out memory got,,) = _race(ids, trk, cfg, chunks[c]);
            _assertSame(ref, got, string.concat("chunk ", vm.toString(chunks[c])));
        }
    }

    // --------------------------------------------------------------- tests
    /// mixed field on ROOKIE: 2 pre-trained tabular pets (non-empty Q rows,
    /// unseen-state cache entries), 1 NN (kind 2) brain, 1 fresh car; Lane
    /// Blotto duels (in-race duel learning via the overlay), race nerves.
    function test_resumable_matches_runRace_mixed() public {
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        uint256 trk = tm.addTrack(w, h, tiles);
        uint256[] memory ids = _ids(4, 1);
        for (uint32 s; s < 6; s++) {
            QRaceEngine.RaceCfg memory t;
            t.training = true; t.epsPct = 50; t.decay = true; t.raceEps = new uint8[](0);
            t.seed = s + 11; t.alphaPpm = 100_000;
            uint256[] memory two = new uint256[](2);
            two[0] = ids[0]; two[1] = ids[1];
            engine.runRace(PLAYER, two, trk, t);
        }
        engine.setBrainKind(ids[2], 2, 77);
        QRaceEngine.RaceCfg memory cfg;
        cfg.raceEps = new uint8[](4);
        cfg.raceEps[0] = 10; cfg.raceEps[1] = 5; cfg.raceEps[2] = 0; cfg.raceEps[3] = 20;
        cfg.seed = 4242;
        cfg.duelGame = 1;
        cfg.opponentSense = true;
        cfg.nnExtInputs = true;
        _equivalence(ids, trk, cfg);
    }

    /// crates + plots under EVENT_COUNT (full tick budget, persisted crate /
    /// plot / tend-tick overlays), RPS duels
    function test_resumable_matches_runRace_overlays() public {
        uint256 trk = _farm();
        uint256[] memory ids = _ids(2, 2);
        QRaceEngine.RaceCfg memory cfg;
        cfg.raceEps = new uint8[](2);
        cfg.raceEps[0] = 30; cfg.raceEps[1] = 30;
        cfg.seed = 99;
        cfg.maxTicks = 40;
        cfg.winCond = 2;        // EVENT_COUNT
        cfg.winEventClass = 2;  // EV_HARVEST
        cfg.ripenTicks = 2;
        _equivalence(ids, trk, cfg);
    }

    /// CARRY under EVENT_COUNT (2026-09-30): per-car item layers persist across
    /// chunks, and CARRY WORK DONE can end the race before maxTicks — the
    /// chunked stop rule (_allDone) must agree with the loop's.
    function test_resumable_matches_runRace_carry_work_done() public {
        // 3 wide: starts (1,1) (1,2), item (1,4), deposit (1,6), finish anchor (1,8)
        bytes memory t = new bytes(3 * 10);
        for (uint256 i; i < t.length; i++) t[i] = bytes1(uint8(0x11));
        uint8[8] memory col = [uint8(0x18), 0x18, 0x10, 0x90, 0x10, 0xA0, 0x10, 0x14];
        for (uint256 y; y < 8; y++) t[(y + 1) * 3 + 1] = bytes1(col[y]);
        uint256 trk = tm.addTrack(3, 10, t);
        uint256[] memory ids = _ids(2, 2);
        QRaceEngine.RaceCfg memory cfg;
        cfg.raceEps = new uint8[](2);
        cfg.raceEps[0] = 10; cfg.raceEps[1] = 10;
        cfg.seed = 7;
        cfg.maxTicks = 60;
        cfg.winCond = 2;        // EVENT_COUNT
        cfg.winEventClass = 3;  // EV_DELIVER
        cfg.carryEnabled = true;
        cfg.deliverReward = 40;
        cfg.noContactTiles = 255;
        cfg.nnExtInputs = true;
        _equivalence(ids, trk, cfg);
    }

    function test_resumable_guards() public {
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        uint256 trk = tm.addTrack(w, h, tiles);
        uint256[] memory ids = _ids(1, 3);
        QRaceEngine.RaceCfg memory cfg;
        cfg.raceEps = new uint8[](0);
        cfg.training = true;
        vm.expectRevert(QRaceRunner.ResumableTraining.selector);
        engine.beginRace(PLAYER, ids, trk, cfg);
        cfg.training = false;
        vm.prank(address(0xBAD));
        vm.expectRevert(QRaceEngine.NotAuthorized.selector);
        engine.beginRace(PLAYER, ids, trk, cfg);
        uint256 id = engine.beginRace(PLAYER, ids, trk, cfg);
        vm.expectRevert(QRaceRunner.RaceNotDone.selector);
        engine.finishRace(id);
        engine.setGame(address(0xCA11));
        vm.prank(address(0xCA11));
        vm.expectRevert(QRaceRunner.NotRaceCaller.selector);
        engine.stepRace(id, 5);
    }

    /// Settlement budget: 8 fresh NN (kind 2) cars on GOOWEAVE (duds grinding
    /// the full 100 ticks = the worst case), Lane Blotto, merit contention.
    /// Logs one-shot gas and the largest single step/finish call at chunk 20
    /// (the recommended settle chunk for 8-NN venues; 25 ticks measured 12.57M).
    function test_resumable_8nn_gooweave_step_gas() public {
        uint256 trk = _gooweave();
        uint256[] memory ids = _ids(8, 4);
        for (uint256 i; i < 8; i++) engine.setBrainKind(ids[i], 2, uint32(i + 1));
        QRaceEngine.RaceCfg memory cfg;
        cfg.raceEps = new uint8[](8);
        cfg.seed = 7;
        cfg.duelGame = 1;
        cfg.contentionMode = 1;
        cfg.nnExtInputs = true;
        uint256 snap = vm.snapshotState();
        uint256 g = gasleft();
        (Out memory ref,,) = _race(ids, trk, cfg, 0);
        uint256 oneShot = g - gasleft();
        vm.revertToState(snap);
        (Out memory got, uint256 maxStep, uint256 n) = _race(ids, trk, cfg, 20);
        _assertSame(ref, got, "8nn chunk 20");
        console2.log("8-NN GOOWEAVE one-shot runRace gas", oneShot);
        console2.log("chunk 20: steps", n, "max single call gas", maxStep);
        assertLt(maxStep, 12_000_000, "a settle step must fit ~12M gas");
    }
}
