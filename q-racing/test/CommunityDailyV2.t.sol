// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {IGBase} from "./InvertedGhost.t.sol";
import {WorldRegistry} from "../src/WorldRegistry.sol";
import {CommunityLoops} from "../src/CommunityLoops.sol";
import {InvertedGhost} from "../src/InvertedGhost.sol";
import {WorldDailyMaze} from "../src/WorldDailyMaze.sol";
import {DailyMazeSpec, DG_NONE, DG_WORLD, DG_BRAIN} from "../src/DailyMazeSpec.sol";
import {DailySpecs} from "../script/DailySpecs.sol";

/// Dailies v2 on COMMUNITY worlds (CommunityLoops): creator-chosen at creation —
/// today's maze in the world's style, a daily ghost (NONE | the IG world's
/// BRAIN ghost | a creator BRAIN snapshot), and a ghost tier paid from the
/// world's pot (never minted).
contract CommunityDailyV2Test is IGBase {
    WorldDailyMaze dm;
    uint256 constant POT = 100_000;

    function setUp() public override {
        super.setUp();
        dm = new WorldDailyMaze(tm);
        tm.setAuthor(address(dm), true);
        dm.setRoller(address(loops), true);
        loops.setDailyMaze(dm); // this test deployed loops: it is the deployer
        vm.prank(carol);
        bytesTok.approve(address(loops), type(uint256).max);
        vm.prank(bob);
        bytesTok.approve(address(loops), type(uint256).max);
    }

    /// deposit-funded, 1% per achiever, no cap, 10% per day; the ghost tier 2x
    function _t(uint8 ghostKind, uint16 mult) internal pure returns (WorldRegistry.DailiesTerms memory d) {
        d.enabled = true;
        d.feeAsset = 1; // BYTES
        d.claimBps = 100;
        d.budgetBps = 1_000;
        d.ghostKind = ghostKind;
        d.ghostMultBps = mult;
    }

    /// disabled terms (an open world without a challenge daily)
    function _off() internal pure returns (WorldRegistry.DailiesTerms memory d) {}

    function _world(WorldRegistry.DailiesTerms memory d, WorldRegistry.ModeSpec memory m) internal returns (uint32 w) {
        uint256 r = _publish(alice, 0);
        uint256 t = _publish(alice, 22);
        vm.prank(alice);
        w = reg.registerWorldFull(_one(r), t, 400, 100, 60, "Alice World", m, d, new uint16[](0), _noGate());
    }

    function _fund(uint32 w) internal {
        vm.prank(carol);
        loops.fund(w, POT);
    }

    function _pot(uint32 w) internal view returns (uint256 pot) {
        (,, pot,,) = loops.dailyInfo(w);
    }

    /// bob's raised bud in world `w` slot 0 (pet pre-trained on the rung).
    function _bobBud(uint32 w) internal {
        (, uint256[] memory rungs,,,,,,) = reg.worldSpec(w);
        uint256 pet = _pet(bob, rungs[0], 64);
        vm.prank(bob);
        cc.budFromPet(w, 0, pet, 7);
        _train(bob, w, 0, 64);
    }

    // ========================================================= validation

    function test_v2_terms_validated_at_creation() public {
        WorldRegistry.ModeSpec memory none;
        uint256 r = _publish(alice, 0);
        uint256 t = _publish(alice, 22);
        WorldRegistry.DailiesTerms[8] memory bad;
        bad[0] = _t(3, 20_000); // SCRIPTED is not a daily ghost kind
        bad[1] = _t(DG_BRAIN, 10_000); // the ghost tier must pay MORE than base
        bad[2] = _t(DG_BRAIN, 30_001); // <= 3x
        bad[3] = _t(DG_NONE, 20_000); // no ghost, no ghost multiple
        bad[4] = _t(DG_WORLD, 20_000); // WORLD needs an IG (open) world
        bad[5] = _t(DG_NONE, 0);
        bad[5].maze = DailySpecs.shooting(); // crates undeclared in this world's ModeSpec
        bad[6] = _t(DG_NONE, 0);
        bad[6].maze = DailySpecs.movement();
        bad[6].maze.w = 15; // over MAX_DIM
        bad[7] = _t(DG_NONE, 0);
        bad[7].maze.goo = 1; // half-configured (w == 0)
        for (uint256 i; i < bad.length; i++) {
            vm.prank(alice);
            vm.expectRevert(WorldRegistry.BadDailies.selector);
            reg.registerWorldFull(_one(r), t, 400, 100, 60, "x", none, bad[i], new uint16[](0), _noGate());
        }
        // a world that DECLARES crates may use them
        WorldRegistry.ModeSpec memory crates;
        crates.tileClasses = hex"f0";
        WorldRegistry.DailiesTerms memory ok = _t(DG_BRAIN, 20_000);
        ok.maze = DailySpecs.shooting();
        vm.prank(alice);
        uint32 w = reg.registerWorldFull(_one(r), t, 400, 100, 60, "crates", crates, ok, new uint16[](0), _noGate());
        WorldRegistry.DailiesTerms memory got = reg.dailiesOf(w);
        assertEq(got.maze.crates, 3, "maze terms stored");
        assertEq(got.ghostKind, DG_BRAIN);
        assertEq(got.ghostMultBps, 20_000);
        // an open world's CHALLENGE daily (owner ruling 2026-09-29 — this used
        // to revert): accepted WITH a maze (no rungs to fall back on); its
        // entries carry no terms of their own and resolve to it (2026-10-03)
        uint256 bt = _publish(carol, 23);
        vm.prank(carol);
        vm.expectRevert(WorldRegistry.BadDailies.selector);
        reg.registerOpenWorldFull(bt, 400, 100, 60, "boss", none, _t(DG_WORLD, 15_000)); // no maze
        WorldRegistry.DailiesTerms memory cd = _t(DG_WORLD, 15_000);
        cd.maze = DailySpecs.movement();
        vm.prank(carol);
        uint32 boss = reg.registerOpenWorldFull(bt, 400, 100, 60, "boss", none, cd);
        assertTrue(reg.dailiesOf(boss).enabled, "open worlds carry challenge dailies");
        uint256 er = _publish(alice, 0);
        vm.prank(alice);
        uint32 entry = _regEntry(boss, _one(er), "curriculum");
        assertEq(reg.dailiesWorld(entry), boss, "an entry's dailies world is its IG world");
        assertEq(reg.dailiesOf(entry).ghostKind, DG_WORLD, "the entry reads the challenge daily's terms");
    }

    // ================================================== BRAIN ghost + tiers

    /// Before the creator's snapshot the daily is solo (base tier); after it,
    /// beating the ghost pays the ghost tier from the pot, minus what the
    /// wallet already took today. Snapshot is creator-only and set-once.
    /// BYTES supply never changes.
    function test_brain_snapshot_and_ghost_tier_from_pot() public {
        WorldRegistry.ModeSpec memory none;
        uint32 w = _world(_t(DG_BRAIN, 20_000), none);
        _fund(w);
        _bobBud(w);
        uint256 supply0 = bytesTok.totalSupply();
        uint32 day = loops.today();

        // no snapshot yet: solo, base tier = 1% of the pot
        assertEq(loops.dailyGhostOf(w), 0);
        vm.prank(bob);
        (bool a, uint256 paid) = loops.claimDaily(w, 0);
        assertTrue(a);
        assertEq(paid, 1_000, "base: 1% of 100_000");

        // the creator snapshots a (blank) bud of theirs as the daily ghost
        uint256 alicePet = petNFT.mint(alice);
        vm.prank(alice);
        cc.budFromPet(w, 0, alicePet, 1);
        vm.prank(bob);
        vm.expectRevert(CommunityLoops.NotWorldOwner.selector);
        loops.snapshotDailyGhost(w, w, 0);
        vm.prank(alice);
        loops.snapshotDailyGhost(w, w, 0);
        uint256 g = loops.dailyGhostOf(w);
        assertEq(g, loops.dailyGhostCarIdOf(w));
        vm.prank(alice);
        vm.expectRevert(CommunityLoops.AlreadySet.selector);
        loops.snapshotDailyGhost(w, w, 0);

        // head-to-head, bob beats the blank ghost: ghost tier = 2% of the
        // (now 99_000) pot, minus the 1_000 already paid today
        uint256 b0 = bytesTok.balanceOf(bob);
        vm.recordLogs();
        vm.prank(bob);
        (a, paid) = loops.claimDaily(w, 0);
        assertTrue(a);
        assertTrue(_beat(), "beat the ghost");
        assertEq(paid, loops.tierPayoutFor(99_000, 100, 0, 20_000, 1_000, 10_000 - 1_000));
        assertEq(paid, 980);
        assertEq(bytesTok.balanceOf(bob) - b0, 980);
        assertEq(loops.dailyPaid(day, w, bob), 1_980, "2x base in total");
        assertTrue(loops.dailyGhostClaimed(day, w, bob));
        // both tiers spent for today
        vm.prank(bob);
        (, paid) = loops.claimDaily(w, 0);
        assertEq(paid, 0, "once per tier per day");

        // next day: straight to the ghost tier = 2% of the pot
        vm.warp(block.timestamp + 1 days);
        uint256 pot = _pot(w);
        vm.prank(bob);
        (, paid) = loops.claimDaily(w, 0);
        assertEq(paid, pot * 100 / 10_000 * 2, "ghost tier alone");
        assertEq(bytesTok.totalSupply(), supply0, "community dailies never mint");
    }

    /// NONE / BRAIN guards.
    function test_snapshot_requires_brain_kind() public {
        WorldRegistry.ModeSpec memory none;
        uint32 w = _world(_t(DG_NONE, 0), none);
        uint256 alicePet = petNFT.mint(alice);
        vm.prank(alice);
        cc.budFromPet(w, 0, alicePet, 1);
        vm.prank(alice);
        vm.expectRevert(CommunityLoops.NotBrainGhost.selector);
        loops.snapshotDailyGhost(w, w, 0);
        assertEq(loops.dailyGhostOf(w), 0);
    }

    function _beat() internal returns (bool beat) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = keccak256("DailyGhostRun(address,uint32,uint32,uint256,bool,uint256)");
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == sig) {
                (,, beat,) = abi.decode(logs[i].data, (uint32, uint256, bool, uint256));
                return beat;
            }
        }
        revert("no DailyGhostRun");
    }

    // ============================================ WORLD ghost (IG BRAIN)

    /// DG_WORLD (an IG world's challenge daily) races the IG's posted BRAIN
    /// ghost, for a claim via ANY entry (an entry resolves to its open world;
    /// the head-to-head claim itself: test/ChallengeDaily.t.sol); a TIME_BAR
    /// IG has no car -> solo.
    function test_world_ghost_is_the_ig_brain_ghost() public {
        WorldRegistry.ModeSpec memory none;
        WorldRegistry.DailiesTerms memory cd = _t(DG_WORLD, 15_000);
        cd.maze = DailySpecs.movement();
        uint256 bt = _publish(carol, 23);
        vm.prank(carol);
        uint32 boss = reg.registerOpenWorldFull(bt, 400, 100, 60, "boss", none, cd);
        InvertedGhost.GhostSpec memory s = _spec(BRAIN);
        s.sourceKind = 0; // SRC_PET: an untrained brain, a beatable boss
        s.petId = petNFT.mint(carol);
        vm.prank(carol);
        ig.postChallenge(boss, s, _terms(FEE_CDT, 0, 0));
        uint256 r = _publish(alice, 0);
        vm.prank(alice);
        uint32 entry = _regEntry(boss, _one(r), "curriculum");
        assertEq(loops.dailyGhostOf(boss), ig.ghostCarIdOf(boss), "the IG's BRAIN ghost");
        assertEq(loops.dailyGhostOf(entry), ig.ghostCarIdOf(boss), "via any entry: the same challenge daily");
        _fund(entry);
        assertEq(_pot(boss), POT, "a deposit via an entry funds the challenge pot");

        // a TIME_BAR IG posts no car: the daily is solo
        uint256 bt2 = _publish(carol, 97);
        vm.prank(carol);
        uint32 boss2 = reg.registerOpenWorldFull(bt2, 400, 100, 60, "boss2", none, cd);
        vm.prank(carol);
        ig.postChallenge(boss2, _spec(TIME_BAR), _terms(FEE_CDT, 0, 0));
        uint256 r2 = _publish(alice, 22);
        vm.prank(alice);
        uint32 entry2 = _regEntry(boss2, _one(r2), "curriculum2");
        assertEq(loops.dailyGhostOf(entry2), 0, "TIME_BAR: no ghost car");
    }

    // ================================================================ maze

    /// A community world's daily races TODAY'S maze in its style (rolled once
    /// per dailies world per day, permissionlessly), not its rung.
    function test_community_daily_races_the_rolled_maze() public {
        WorldRegistry.ModeSpec memory none;
        WorldRegistry.DailiesTerms memory d = _t(DG_NONE, 0);
        d.maze = DailySpecs.movement();
        uint32 w = _world(d, none);
        vm.prank(dave); // anyone may roll
        (bool ok, uint256 maze) = loops.rollDaily(w);
        assertTrue(ok);
        (bool rolled, bool ok2, uint256 id) = dm.dailyOf(address(loops), w, loops.today());
        assertTrue(rolled && ok2);
        assertEq(id, maze);
        _bobBud(w);
        vm.expectEmit(true, true, false, false, address(loops));
        emit CommunityLoops.DailyRun(bob, w, 0, loops.today(), maze, false, 0);
        vm.prank(bob);
        loops.claimDaily(w, 0);
        (, uint256[] memory rungs,,,,,,) = reg.worldSpec(w);
        assertTrue(maze != rungs[0]);
        // campaign and community worlds with the same id get different mazes
        // (the seed space differs)
        assertTrue(dm.previewSeed(1, w, loops.today(), 0) != dm.previewSeed(2, w, loops.today(), 0));
    }

    /// The DailyRun event carries the maze track (checked field by field).
    function test_community_daily_event_track_is_maze() public {
        WorldRegistry.ModeSpec memory none;
        WorldRegistry.DailiesTerms memory d = _t(DG_NONE, 0);
        d.maze = DailySpecs.movement();
        uint32 w = _world(d, none);
        _bobBud(w);
        vm.recordLogs();
        vm.prank(bob);
        loops.claimDaily(w, 0);
        (,, uint256 maze) = dm.dailyOf(address(loops), w, loops.today());
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = keccak256("DailyRun(address,uint32,uint8,uint32,uint256,bool,uint256)");
        bool seen;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(loops) && logs[i].topics[0] == sig) {
                (,, uint256 track,,) = abi.decode(logs[i].data, (uint8, uint32, uint256, bool, uint256));
                assertEq(track, maze, "raced the rolled maze");
                seen = true;
            }
        }
        assertTrue(seen);
    }

    function test_set_daily_maze_deployer_once() public {
        vm.prank(bob);
        vm.expectRevert(CommunityLoops.NotDeployer.selector);
        loops.setDailyMaze(dm);
        vm.expectRevert(CommunityLoops.AlreadySet.selector);
        loops.setDailyMaze(dm);
    }
}
