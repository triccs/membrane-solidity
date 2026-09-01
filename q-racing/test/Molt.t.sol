// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {GhostPack} from "../src/GhostPack.sol";
import {TrackData} from "../script/TrackData.sol";

/// Exercises the Ghost pack "molt" protocol end to end against the real engine.
/// Setup mirrors Breed.t.sol: TrackManager + QRaceEngine + the ROOKIE track,
/// engine.setGame(this) so the test can seed, plus engine.setCaller(pack, true)
/// so the pack can drive the engine itself.
contract MoltTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    GhostPack pack;
    uint256 track;      // ROOKIE — the pack is trained/eval'd here
    uint256 hardTrack;  // PRO — an UNSEEN track, used to force probation failure

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
        pack = new GhostPack(engine);
        engine.setCaller(address(pack), true); // pack calls runRace/breedBrains directly
        pack.setTrainer(address(this), true);   // the test acts as the game/trainer

        (uint8 w, uint8 h, bytes memory t) = TrackData.ROOKIE();
        track = tm.addTrack(w, h, t);
        (uint8 pw, uint8 ph, bytes memory pt) = TrackData.PRO();
        hardTrack = tm.addTrack(pw, ph, pt);
    }

    // ---- helpers ----------------------------------------------------------
    /// Absorb one full cadence (MOLT_CADENCE * PACK_SIZE races), which also
    /// trains each member ~MOLT_CADENCE times on `track`.
    function _seedToCadence() internal {
        uint256 need = pack.MOLT_CADENCE() * pack.PACK_SIZE();
        for (uint256 i; i < need; i++) pack.absorb(track, 0);
    }

    function _brainHash(uint256 id) internal view returns (bytes32) {
        (uint32[] memory h, uint32[] memory q) = engine.getBrain(id);
        return keccak256(abi.encode(h, q));
    }

    /// Run a molt and decode its Molt event.
    function _molt(uint256 trackId) internal returns (uint256 culledSlot, uint256 championSlot, bool passed) {
        vm.recordLogs();
        pack.molt(trackId);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = keccak256("Molt(uint256,uint256,uint256,bool,uint256[])");
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == sig) {
                (culledSlot, championSlot, passed,) =
                    abi.decode(logs[i].data, (uint256, uint256, bool, uint256[]));
                return (culledSlot, championSlot, passed);
            }
        }
        revert("no Molt event");
    }

    // ---- 1) seeding flips moltReady at exactly the cadence ----------------
    function test_moltReady_flips_at_cadence() public {
        uint256 need = pack.MOLT_CADENCE() * pack.PACK_SIZE();
        assertFalse(pack.moltReady(), "not ready at zero");
        for (uint256 i; i < need - 1; i++) pack.absorb(track, 0);
        assertFalse(pack.moltReady(), "still not ready one short of cadence");
        pack.absorb(track, 0);
        assertTrue(pack.moltReady(), "ready exactly at cadence");
        assertEq(pack.absorbedSinceMolt(), need, "counter equals full cadence");
    }

    // ---- 2) molt: champion is a top scorer, gen++, counter resets, cull mutates
    function test_molt_selects_champion_and_rebreeds_cull() public {
        _seedToCadence();
        assertTrue(pack.moltReady());

        // snapshot every member's brain before the molt
        (uint256[] memory ids,,) = pack.packStats();
        bytes32[] memory before = new bytes32[](ids.length);
        for (uint256 i; i < ids.length; i++) before[i] = _brainHash(ids[i]);

        (uint256 culledSlot, uint256 championSlot, ) = _molt(track);

        // generation incremented, cadence counter reset
        assertEq(pack.generation(), 1, "generation incremented");
        assertEq(pack.absorbedSinceMolt(), 0, "cadence counter reset");

        // champion slot recorded, and it really is the top eval scorer
        assertEq(pack.championIdx(), championSlot, "championIdx matches event");
        (, , uint256[] memory finishes) = pack.packStats();
        // championSlot's recorded eval must be the max across the pack
        for (uint256 i; i < finishes.length; i++) {
            if (i == championSlot) continue;
            assertGe(finishes[championSlot], finishes[i], "champion is a top scorer");
        }

        // the culled slot's brain changed: it was wiped and re-bred
        bytes32 afterCulled = _brainHash(ids[culledSlot]);
        assertTrue(afterCulled != before[culledSlot], "culled brain changed after molt");
        // structural guarantee: a bred child inherits the UNION of its parents'
        // states, so it knows at least as many states as either surviving parent
        (uint32 champStates,,) = engine.brainStats(ids[championSlot]);
        (uint32 culledStates,,) = engine.brainStats(ids[culledSlot]);
        assertGe(culledStates, champStates, "child covers >= champion's states");
        assertTrue(culledSlot != championSlot, "champion is never culled");
    }

    // ---- 3) probation fallback: DETERMINISTICALLY exercise the clone path --
    // A well-trained pack generalizes even to an unseen track (measured: it
    // still passes probation on PRO), so to force the fallback we WIPE every
    // member's brain right before the molt. Empty brains near-random-walk and
    // cannot finish 5 of 6 on the larger PRO maze, so the bred child fails
    // probation and molt() must fall back to a mutation-free CLONE of the
    // champion — breedBrains(champ, champ, culled, seed, 0). We assert both the
    // event `passed` flag is false AND that the clone actually ran (the culled
    // member's brain equals the champion's, bit for bit).
    function test_probation_fallback_clone_path() public {
        _seedToCadence();
        // wipe all four brains so no member — nor any bred child — can pass
        uint256[] memory ids = pack.memberIds();
        for (uint256 i; i < ids.length; i++) engine.resetBrain(ids[i]);

        (uint256 culledSlot, uint256 championSlot, bool passed) = _molt(hardTrack);
        emit log_named_uint("probation passed (1=yes)", passed ? 1 : 0);

        assertFalse(passed, "empty-brained child must fail probation");
        // clone fallback ran: breedBrains(champ, champ, culled, seed, 0) is an
        // exact clone, so the culled member's brain equals the champion's.
        assertEq(
            _brainHash(ids[culledSlot]),
            _brainHash(ids[championSlot]),
            "failed child was replaced by an exact clone of the champion"
        );
        assertTrue(culledSlot != championSlot, "champion is never culled");
    }

    // ---- 4) guards --------------------------------------------------------
    function test_molt_before_ready_reverts() public {
        assertFalse(pack.moltReady());
        vm.expectRevert(GhostPack.NotReady.selector);
        pack.molt(track);
    }

    function test_absorb_from_non_trainer_reverts() public {
        vm.prank(address(0xBAD));
        vm.expectRevert(GhostPack.NotTrainer.selector);
        pack.absorb(track, 0);
    }

    // ---- 5) gas: one molt (tens of millions is expected/fine on anvil) -----
    function test_molt_gas() public {
        _seedToCadence();
        uint256 g0 = gasleft();
        pack.molt(track);
        uint256 used = g0 - gasleft();
        emit log_named_uint("gas: one molt", used);
        // ~30 engine races (24 eval + 6 probation) + breeding — bounded, not a limit assert
        assertGt(used, 0);
    }
}
