// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// Regression coverage for on-chain realm tracks (extension plane + NN world
// channels) and the NN brain management surface. Fast — runs in the default
// suite, unlike the *Sim.t.sol research harnesses.

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {TrackData} from "../script/TrackData.sol";

contract NNRealmTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256 canonical;
    uint256 realm;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        canonical = tm.addTrack(w, h, tiles);
        // realm variant: same geometry, world channel 0 painted on every
        // non-wall cell of the top half (arbitrary author signal)
        bytes memory plane = new bytes(uint256(w) * uint256(h) * 2);
        for (uint256 i; i < uint256(w) * uint256(h) / 2; i++) {
            if (uint8(tiles[i]) & 1 == 0) plane[i * 2] = 0x01;
        }
        realm = tm.addRealmTrack(w, h, tiles, plane);
    }

    function test_isRealmFlags() public view {
        assertTrue(tm.isRealm(realm));
        assertFalse(tm.isRealm(canonical));
        assertEq(tm.trackExt(canonical).length, 0);
        assertGt(tm.trackExt(realm).length, 0);
    }

    function test_extPlaneDimsRevert() public {
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        vm.expectRevert();
        tm.addRealmTrack(w, h, tiles, new bytes(3));
    }

    /// An MLP car trains and races on a realm track end-to-end — exercises
    /// the world-channel observation, extended cache keys, history ext, and
    /// the activeFrom decode path.
    function test_mlpTrainsOnRealmTrack() public {
        engine.setBrainKind(42, 2, 1234);
        uint256[] memory ids = new uint256[](1);
        ids[0] = 42;
        for (uint32 s = 0; s < 10; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            cfg.epsPct = 50;
            cfg.raceEps = new uint8[](0);
            cfg.seed = 100 + s * 137;
            cfg.alphaPpm = 12_500;
            engine.runRace(address(this), ids, realm, cfg);
        }
        QRaceEngine.RaceCfg memory evalCfg;
        evalCfg.raceEps = new uint8[](1);
        evalCfg.seed = 999;
        (uint8 rank,,) = engine.runRace(address(this), ids, realm, evalCfg);
        assertEq(rank, 0); // solo race completes, subject ranked
    }

    /// Tabular cars are untouched by realm planes (ext is NN-only).
    function test_tabularRacesRealmTrack() public {
        uint256[] memory ids = new uint256[](1);
        ids[0] = 7;
        QRaceEngine.RaceCfg memory cfg;
        cfg.training = true;
        cfg.epsPct = 50;
        cfg.raceEps = new uint8[](0);
        cfg.seed = 555;
        engine.runRace(address(this), ids, realm, cfg);
    }

    /// Brain management surface: kind switch wipes, reset re-derives, breed
    /// requires kind agreement.
    function test_brainManagement() public {
        engine.setBrainKind(1, 2, 11);
        (uint8 k, uint256[] memory w1) = engine.getNNBrain(1);
        assertEq(k, 2);
        assertEq(w1.length, 78); // Q8.8 int16 lanes (finding #10 fix)

        engine.resetBrain(1);
        (, uint256[] memory w2) = engine.getNNBrain(1);
        for (uint256 i; i < w1.length; i++) {
            assertEq(w1[i], w2[i]); // deterministic re-init from stored seed
        }

        engine.setBrainKind(2, 2, 22);
        engine.setBrainKind(3, 2, 33);
        engine.breedBrains(1, 2, 3, 77, 15, 100); // same-kind: ok
        vm.expectRevert(bytes("brain kind mismatch"));
        engine.breedBrains(1, 2, 4, 77, 15, 100); // child kind 0: revert

        engine.setBrainKind(1, 0, 0); // back to tabular
        (uint8 k0, uint256[] memory w0) = engine.getNNBrain(1);
        assertEq(k0, 0);
        assertEq(w0.length, 0);
    }

    /// nnQRow view returns a differentiated row shape (UI heatmap path).
    function test_nnQRowView() public {
        engine.setBrainKind(9, 2, 99);
        int8[4] memory q = engine.nnQRow(9, 0x4443); // Finish U, Normal else
        // adaptive quantization pins the best action at 127
        bool has127;
        for (uint256 a; a < 4; a++) {
            if (q[a] == 127) has127 = true;
        }
        assertTrue(has127);
    }
}
