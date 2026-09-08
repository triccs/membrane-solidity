// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {TrackData} from "../script/TrackData.sol";

contract BreedTest is Test {
    TrackManager tm; QRaceEngine engine; uint256 track;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
        (uint8 w, uint8 h, bytes memory t) = TrackData.ROOKIE();
        track = tm.addTrack(w, h, t);
    }

    function _train(uint256 id, uint32 n, uint32 base) internal {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 s; s < n; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            uint256 drop = uint256(s) * 4 / 10;
            cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.seed = base + s * 137;
            cfg.alphaPpm = 100_000;
            engine.runRace(address(uint160(id)), ids, track, cfg);
        }
    }
    function _finishes(uint256 id, uint32 n) internal returns (uint32 f) {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 r; r < n; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](1);
            cfg.raceEps[0] = 3;
            cfg.seed = 5000 + r * 977;
            (, bool fin,) = engine.runRace(address(uint160(id)), ids, track, cfg);
            if (fin) f++;
        }
    }

    /// The molt primitive: two converged parents must produce a child whose
    /// brain is a real mixture and which (usually) still finishes. We assert
    /// structure deterministically and viability on a fixed seed.
    function test_breed_produces_viable_mixed_child() public {
        _train(101, 160, 500000);
        _train(102, 160, 531337);
        (uint32 fa,,) = engine.brainStats(101);
        (uint32 fb,,) = engine.brainStats(102);
        assertGt(fa, 5); assertGt(fb, 5);

        // A single breed may produce a broken child — measured 17-25% of the
        // time (demo/analysis/molt.js), which is exactly why the molt protocol
        // probation-tests before fielding. Assert the PROTOCOL: within a few
        // seeds, probation finds a viable child, and every child inherits the
        // union of parent states.
        uint32 viable;
        uint32 rejects;
        for (uint32 s = 1; s <= 6 && viable == 0; s++) {
            uint256 childId = 200 + s;
            engine.breedBrains(101, 102, childId, s * 42, 15, 100);
            (uint32 fc,,) = engine.brainStats(childId);
            assertGe(fc, fa > fb ? fa : fb, "child inherits at least the larger parent's coverage");
            uint32 fin = _finishes(childId, 6);
            if (fin >= 5) viable = uint32(childId); else rejects++;
        }
        emit log_named_uint("probation rejects before a viable child", rejects);
        assertGt(viable, 0, "probation must find a viable child within 6 seeds");
    }

    function test_breed_wipes_previous_child_brain() public {
        _train(201, 40, 700000);          // child has an old brain
        _train(202, 160, 500000);
        _train(203, 160, 531337);
        (uint32 before,,) = engine.brainStats(201);
        assertGt(before, 0);
        engine.breedBrains(202, 203, 201, 7, 15, 100);
        (uint32 afterN,,) = engine.brainStats(201);
        (uint32 fa,,) = engine.brainStats(202);
        (uint32 fb,,) = engine.brainStats(203);
        assertGe(afterN, fa > fb ? fa : fb);
        // determinism: same parents+seed → identical child
        engine.breedBrains(202, 203, 204, 7, 15, 100);
        (uint32[] memory h1, uint32[] memory q1) = engine.getBrain(201);
        (uint32[] memory h2, uint32[] memory q2) = engine.getBrain(204);
        assertEq(keccak256(abi.encode(h1, q1)), keccak256(abi.encode(h2, q2)), "breeding is deterministic in (parents, seed)");
    }

    function test_breed_requires_authorization() public {
        vm.prank(address(0xBAD));
        vm.expectRevert(QRaceEngine.NotAuthorized.selector);
        engine.breedBrains(1, 2, 3, 1, 15, 100);
    }
}
