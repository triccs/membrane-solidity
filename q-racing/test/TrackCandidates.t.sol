// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// Conformance: the frozen hex in TrackDataCandidates matches the ASCII maps
// the LineSpreadSim research ran on, and TrackManager accepts them with the
// measured par / start counts.

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {TrackDataCandidates} from "../script/TrackDataCandidates.sol";
import {TrackData} from "../script/TrackData.sol";

contract TrackCandidatesTest is Test {
    TrackManager tm;

    function setUp() public {
        tm = new TrackManager();
    }

    function test_venturi_addsWithPar19_oneStart() public {
        (uint8 w, uint8 h, bytes memory tiles) = TrackDataCandidates.VENTURI();
        uint256 id = tm.addTrack(w, h, tiles);
        (,, uint16 fastest,,, bytes memory starts) = tm.getTrack(id);
        assertEq(fastest, 19, "par");
        assertEq(starts.length / 2, 1, "starts");
    }

    function test_twinstart_addsWithPar13_twoStarts() public {
        (uint8 w, uint8 h, bytes memory tiles) = TrackDataCandidates.TWINSTART();
        uint256 id = tm.addTrack(w, h, tiles);
        (,, uint16 fastest,,, bytes memory starts) = tm.getTrack(id);
        assertEq(fastest, 13, "par");
        assertEq(starts.length / 2, 2, "starts");
        // starts scan row-major: A=(1,3) before B=(1,9)
        assertEq(uint8(starts[0]), 1);
        assertEq(uint8(starts[1]), 3);
        assertEq(uint8(starts[2]), 1);
        assertEq(uint8(starts[3]), 9);
    }

    // ---- promoted lineup tracks in TrackData (2026-08-30) ----

    function test_lineup_quadstart() public {
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.QUADSTART();
        uint256 id = tm.addTrack(w, h, tiles);
        (,, uint16 fastest,,, bytes memory starts) = tm.getTrack(id);
        assertEq(fastest, 10, "par");
        assertEq(starts.length / 2, 4, "starts");
        assertTrue(tm.equidistantStarts(id), "must rotation-train (D13)");
    }

    function test_lineup_quadstartM() public {
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.QUADSTARTM();
        uint256 id = tm.addTrack(w, h, tiles);
        (,, uint16 fastest,,, bytes memory starts) = tm.getTrack(id);
        assertEq(fastest, 10, "par");
        assertEq(starts.length / 2, 4, "starts");
        assertTrue(tm.equidistantStarts(id), "must rotation-train (D13)");
    }

    function test_lineup_twinstart() public {
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.TWINSTART();
        uint256 id = tm.addTrack(w, h, tiles);
        (,, uint16 fastest,,, bytes memory starts) = tm.getTrack(id);
        assertEq(fastest, 13, "par");
        assertEq(starts.length / 2, 2, "starts");
        assertTrue(tm.equidistantStarts(id), "must rotation-train (D13)");
    }

    function test_legacy_tracks_do_not_rotate() public {
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        uint256 id = tm.addTrack(w, h, tiles);
        assertFalse(tm.equidistantStarts(id), "rookie starts are unequal: legacy training");
    }
}
