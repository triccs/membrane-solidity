// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// REPLAY MODE TAIL (DEV-NOTES "QUEUE — replay format gaps", 2026-09-27).
// RaceReplay now carries (modeFlags, ripenTicks) after (pbp, rps) so a renderer
// no longer has to hard-code DEFAULT_RIPEN_TICKS or infer carry/ram from byte
// signatures. Pins: (1) the flag packing (bit0 carry, bit1 ram, bit2 draft,
// bits 3-7 = 0), (2) ripenTicks is the EFFECTIVE timer (cfg value, or the
// engine default 3 when cfg leaves it 0), and (3) the new tail is OFF the
// commitment — replayHash is still keccak256(abi.encode(pbp, rps)).

import {Test, Vm} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {ReplayLog} from "./ReplayLog.sol";

contract ReplayModeTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256 trk;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
        // 3x8 walled 1-wide corridor: start at the top, finish at the bottom.
        uint8 w = 3;
        uint8 h = 8;
        bytes memory t = new bytes(uint256(w) * h);
        for (uint256 i; i < t.length; i++) t[i] = bytes1(uint8(0x01));
        for (uint256 y = 1; y + 1 < h; y++) t[y * w + 1] = bytes1(uint8(0x10));
        t[1 * w + 1] = bytes1(uint8(0x18));
        t[2 * w + 1] = bytes1(uint8(0x18));
        t[(h - 2) * w + 1] = bytes1(uint8(0x14));
        trk = tm.addTrack(w, h, t);
    }

    function _race(bool carry, bool ram, bool draft, uint8 ripen)
        internal
        returns (uint8 flags, uint8 rt, bytes memory pbp, bytes memory rps)
    {
        uint256[] memory ids = new uint256[](2);
        ids[0] = 81_001;
        ids[1] = 81_002;
        QRaceEngine.RaceCfg memory cfg;
        cfg.raceEps = new uint8[](0);
        cfg.seed = 4242;
        cfg.maxTicks = 20;
        cfg.carryEnabled = carry;
        cfg.ramEnabled = ram;
        cfg.draftEnabled = draft;
        cfg.ripenTicks = ripen;
        vm.recordLogs();
        engine.runRace(address(this), ids, trk, cfg);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (flags, rt) = ReplayLog.lastMode(logs);
        (,, pbp, rps) = ReplayLog.last(logs);
    }

    function _hash() internal view returns (bytes32 h) {
        (,,,,, h,,,) = engine.getLastRace(address(this));
    }

    function test_modeFlagsPacking() public {
        (uint8 f,,,) = _race(false, false, false, 0);
        assertEq(f, 0, "legacy race: no flags");
        (f,,,) = _race(true, false, false, 0);
        assertEq(f, 1, "carry = bit0");
        (f,,,) = _race(false, true, false, 0);
        assertEq(f, 2, "ram = bit1");
        (f,,,) = _race(false, false, true, 0);
        assertEq(f, 4, "draft = bit2");
        (f,,,) = _race(true, true, true, 0);
        assertEq(f, 7, "all three; bits 3-7 reserved 0");
    }

    function test_ripenTicksIsEffectiveTimer() public {
        (, uint8 rt,,) = _race(false, false, false, 0);
        assertEq(rt, 3, "cfg 0 -> engine DEFAULT_RIPEN_TICKS");
        (, rt,,) = _race(false, false, false, 9);
        assertEq(rt, 9, "explicit cfg.ripenTicks passes through");
    }

    function test_replayHashUnchangedByModeTail() public {
        // Same race from the SAME state (duel brains learn even off-training,
        // so each comparison arm starts from one snapshot), different ripen
        // timer (inert on a plot-free track): the event tail differs but the
        // committed replay is byte-identical, and the hash commits to it.
        uint256 snap = vm.snapshotState();
        (,, bytes memory pbp, bytes memory rps) = _race(false, false, false, 0);
        assertEq(_hash(), keccak256(abi.encode(pbp, rps)), "hash commits to (pbp, rps) only");
        vm.revertToState(snap);
        (, uint8 rt, bytes memory pbp2, bytes memory rps2) = _race(false, false, false, 7);
        assertEq(rt, 7);
        assertEq(_hash(), keccak256(abi.encode(pbp2, rps2)), "hash commits to (pbp, rps) only");
        assertEq(keccak256(abi.encode(pbp2, rps2)), keccak256(abi.encode(pbp, rps)), "tail is off the replay");
    }
}
