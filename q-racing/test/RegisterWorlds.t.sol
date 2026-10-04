// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// REGISTER-WORLDS REGRESSION TEST — DEFAULT profile (fast, no research sim).
//
// Exercises the exact same script/WorldBuilder.sol#build() entrypoint that
// script/RegisterWorlds.s.sol calls, against a fresh TrackManager +
// QRaceEngine + PetNFT + WorldCampaign stack, and asserts the resulting
// world shape matches the spec: World 1 "Movement" (the gated 4-rung FLOW
// curriculum + pooled Trial, research/campaign-trials.md §3-§4) and World 2
// the SPEED world (2026-10-02: SLICK + BOOST gated rungs, pooled Trial), every
// probe/Trial draw tile-distinct from every rung (the on-chain tile guard). test_build_registers_verb_worlds
// covers the two new-VERB worlds: World 3 "Jumping" (4 rungs, not rootable,
// bar 600 MEASURED) and World 4 "Shooting" (5 rungs, not rootable, bar 700
// DRAFT), all-new tracks, verb-tile spot-checks (0xE0 hurdle / 0xF0 crate).

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {WorldBuilder} from "../script/WorldBuilder.sol";
import {ContentBuilder} from "../script/ContentBuilder.sol";
import {WorldRegistry, MS_WIN_EVENT_COUNT, MS_EV_DELIVER} from "../src/WorldRegistry.sol";
import {WorldLoops, IWorldCampaignView} from "../src/WorldLoops.sol";
import {Bytes} from "../src/Bytes.sol";
import {CampaignLib} from "../src/CampaignLib.sol";
import {CurriculumLib} from "../src/CurriculumLib.sol";

contract RegisterWorldsTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    PetNFT petNFT;
    WorldCampaign wc;
    MockCDT cdt;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        petNFT = new PetNFT(address(this));
        cdt = new MockCDT();
        wc = new WorldCampaign(engine, IPetNFTView(address(petNFT)), IERC20(address(cdt)), address(0xD15));
        engine.setCaller(address(wc), true);
    }

    // ---------------------------------------------------------------- W1 / W2
    /// World 1 "Movement": the FLOW curriculum (research/campaign-trials.md
    /// §3-§4, §11) — 3 gated rungs (TURNS, J3, GOO; J1 cut 2026-10-02), per-rung probe pools of
    /// fresh family draws, the pooled Trial; every pool draw is tile-distinct
    /// from every rung and carries its on-chain time-optimal finish.
    function test_w1_flow_curriculum() public {
        WorldBuilder.BuildResult memory r = WorldBuilder.build(tm, wc);
        (uint256[] memory rungs, uint256 trialTrack, bool rootable, bool live,,,) = wc.worldInfo(r.world1Id);
        assertEq(rungs.length, 3, "J1 cut (rung necessity, 2026-10-02)");
        for (uint256 i; i < 3; i++) assertEq(rungs[i], r.w1Rungs[i + 1], "rung order TURNS, J3, GOO");
        assertTrue(rootable && live);
        (WorldCampaign.Gate memory g, uint256 draws, uint16 mult, uint8 need,,) = wc.gateInfo(r.world1Id);
        assertEq(g.probeRaces, 6);
        assertEq(g.reviewRaces, 8);
        assertEq(g.probeEps, 0);
        assertEq(g.rehearseEvery, 4);
        assertEq(g.probeMultBps, 15_000);
        assertEq(g.alphaAfterPpm, 3_125);
        assertEq(draws, 16, "16-draw Trial pool");
        assertEq(mult, 13_000);
        assertEq(need, 7);
        uint256[] memory trial = wc.trialPoolOf(r.world1Id);
        assertEq(trial[0] >> 16, trialTrack, "legacy trialTrack field = the pool's first draw");
        // linear prerequisites (empty mask): pinned by WorldCampaignGate (RungLocked / rungState)
        uint256[3] memory sizes = [uint256(8), 8, 8];
        for (uint256 i; i < 3; i++) {
            uint256[] memory pool = wc.probePoolOf(r.world1Id, i);
            assertEq(pool.length, sizes[i], "probe pool size");
            _checkPool(pool, rungs);
        }
        _checkPool(trial, rungs);
    }

    /// Every pool entry: tiles differ from every rung (and from every other
    /// entry), and the packed optimal time is CampaignLib.optimalTicks.
    function _checkPool(uint256[] memory pool, uint256[] memory rungs) internal view {
        for (uint256 k; k < pool.length; k++) {
            uint256 id = pool[k] >> 16;
            (uint8 w, uint8 h,, bytes memory t,, bytes memory st) = tm.getTrack(id);
            assertEq(uint16(pool[k]), CampaignLib.optimalTicks(w, h, t, st), "packed optimal time");
            bytes32 hs = keccak256(abi.encodePacked(w, h, t));
            for (uint256 i; i < rungs.length; i++) assertTrue(hs != _hash(rungs[i]), "pool draw is never a rung (tiles)");
            for (uint256 m; m < k; m++) assertTrue(hs != _hash(pool[m] >> 16), "distinct draws");
        }
    }

    function _hash(uint256 id) internal view returns (bytes32) {
        (uint8 w, uint8 h,, bytes memory t,,) = tm.getTrack(id);
        return keccak256(abi.encodePacked(w, h, t));
    }

    /// World 2 — the SPEED world (owner ruling 2026-10-02 #1, research/
    /// campaign-trials.md §16): two gated rungs (BOOST boost lanes, SLICK
    /// fast-vs-goo), per-rung probe pools of fresh family draws, a 16-draw pooled Trial
    /// in which EVERY draw carries both skills (a boost lane AND a fast-vs-goo
    /// junction) — a single-rung learner meets an untaught lane pair every race.
    function test_w2_speed_gated() public {
        WorldBuilder.BuildResult memory r = WorldBuilder.build(tm, wc);
        (uint256[] memory rungs,, bool rootable,,,,) = wc.worldInfo(r.world2Id);
        assertEq(rungs.length, 2);
        assertEq(rungs[0], r.w2Rungs[0]);
        assertEq(rungs[1], r.w2Rungs[1]);
        assertFalse(rootable);
        assertTrue(_tilesContain(rungs[0], 0x30), "BOOST: speed-3 lanes");
        assertTrue(_tilesContain(rungs[1], 0x12) && _tilesContain(rungs[1], 0x20), "SLICK: fast vs goo");
        for (uint256 i; i < 2; i++) {
            uint256[] memory pool = wc.probePoolOf(r.world2Id, i);
            assertEq(pool.length, 8);
            _checkPool(pool, rungs);
        }
        (WorldCampaign.Gate memory g, uint256 draws, uint16 mult, uint8 need,,) = wc.gateInfo(r.world2Id);
        assertEq(g.probeRaces, 6);
        assertEq(draws, 16);
        assertEq(mult, 13_000);
        assertEq(need, 6, "6 of 8 (research/campaign-trials.md s16)");
        uint256[] memory trial = wc.trialPoolOf(r.world2Id);
        _checkPool(trial, rungs);
        for (uint256 k; k < trial.length; k++) {
            assertTrue(_countOf(trial[k] >> 16, 0x30) >= 8, "every Trial draw has 2 boost lanes (one 12-cell)");
            assertTrue(_hasFastGooPair(trial[k] >> 16), "every Trial draw has a fast-vs-goo junction");
        }
        // the retired venturi rungs stay built, unregistered
        assertTrue(r.venturiA != 0 && r.venturiE != 0 && r.venturi2D != 0);
        assertTrue(r.world1Id != r.world2Id);
    }

    function _countOf(uint256 id, uint8 b) internal view returns (uint256 n) {
        (,,, bytes memory tiles,,) = tm.getTrack(id);
        for (uint256 i; i < tiles.length; i++) if (uint8(tiles[i]) == b) n++;
    }

    /// A junction whose lanes are FAST (0x20) and GOO (0x12) side by side: a row
    /// with both bytes two columns apart.
    function _hasFastGooPair(uint256 id) internal view returns (bool) {
        (uint8 w, uint8 h,, bytes memory t,,) = tm.getTrack(id);
        for (uint256 y; y < h; y++) {
            for (uint256 x; x + 2 < w; x++) {
                uint8 a = uint8(t[y * w + x]);
                uint8 b = uint8(t[y * w + x + 2]);
                if ((a == 0x20 && b == 0x12) || (a == 0x12 && b == 0x20)) return true;
            }
        }
        return false;
    }

    /// THE TILE GUARD (owner ruling 2026-09-30 #3): the retired W2 Trial —
    /// venturi 0x0C, a byte-identical re-draw of rung 0x0A under another id —
    /// is now refused at registration, as is a pooled-Trial or probe draw that
    /// repeats a rung's tiles.
    function test_tile_guard_refuses_a_redrawn_rung() public {
        uint256[] memory rungs = new uint256[](2);
        rungs[0] = WorldBuilder._buildVenturi(tm, 0x0A);
        rungs[1] = WorldBuilder._buildVenturi(tm, 0x0E);
        uint256 redraw = WorldBuilder._buildVenturi(tm, 0x0C);
        vm.expectRevert();
        wc.registerWorldFull(rungs, redraw, false, 600, 100, 0);
        uint256 fresh = WorldBuilder.buildVenturiRows(tm, 0x183, 7);
        uint32 id = wc.registerWorldFull(rungs, fresh, false, 600, 100, 0);
        uint256[] memory pool = new uint256[](2);
        pool[0] = fresh;
        pool[1] = redraw;
        vm.expectRevert();
        wc.setTrialPool(id, pool, 13_000, 7);
        uint256[][] memory pools = new uint256[][](2);
        pools[0] = pool;
        pools[1] = pool;
        vm.expectRevert();
        wc.setCurriculum(id, pools, new uint64[](0), WorldBuilder.gate());
    }

    /// True if track `id`'s tiles contain at least one byte equal to `b`.
    function _tilesContain(uint256 id, uint8 b) internal view returns (bool) {
        (,,, bytes memory tiles,,) = tm.getTrack(id);
        for (uint256 i; i < tiles.length; i++) {
            if (uint8(tiles[i]) == b) return true;
        }
        return false;
    }

    /// World 3 "Jumping" / World 4 "Shooting" (owner ruling 2026-09-30 #4,
    /// research/campaign-trials.md §6): gated verb worlds on the W1 FLOW family
    /// (hurdle rows / fast-lane crates / crate walls in flow junction blocks),
    /// pooled Trials, and the BRAIN SPEC: buds promote kind 2 -> 3, training
    /// raises only the verb head (0x100 JUMP, 0x0F0 strafe-fire).
    function test_build_registers_verb_worlds() public {
        WorldBuilder.BuildResult memory r = WorldBuilder.build(tm, wc);
        _checkVerbWorld(r.world3Id, r.jumpR0, r.w3Lessons, 0xE0, 0x100, r.w3TrialDraws);
        _checkVerbWorld(r.world4Id, r.crateR0, r.w4Lessons, 0xF0, 0x0F0, r.w4TrialDraws);
        assertTrue(r.world3Id != r.world4Id, "distinct verb world ids");
    }

    function _checkVerbWorld(uint32 id, uint256 r0, uint256[2] memory lessons, uint8 verbTile, uint16 mask, uint256 draws)
        internal
        view
    {
        (uint256[] memory rungs,, bool rootable, bool live,,,) = wc.worldInfo(id);
        assertEq(rungs.length, 3, "R0 + two lessons");
        assertEq(rungs[0], r0);
        assertEq(rungs[1], lessons[0]);
        assertEq(rungs[2], lessons[1]);
        assertFalse(rootable, "verb worlds branch in from a certified bud");
        assertTrue(live);
        (WorldCampaign.Gate memory g, uint256 td,,, uint8 promoteTo, uint16 trainMask) = wc.gateInfo(id);
        assertEq(g.probeRaces, 4, "gated (verb gate: 4 + 4 races)");
        assertEq(g.reviewRaces, 4);
        assertEq(td, draws);
        assertEq(td, 16);
        assertEq(promoteTo, 3, "buds promote to kind 3");
        assertEq(trainMask, mask, "head-only verb training");
        for (uint256 i; i < 3; i++) {
            assertTrue(_tilesContain(rungs[i], verbTile), "every rung carries the verb tile");
            _checkPoolVerb(wc.probePoolOf(id, i), rungs);
        }
        uint256[] memory trial = wc.trialPoolOf(id);
        _checkPoolVerb(trial, rungs);
        for (uint256 k; k < trial.length; k++) {
            assertTrue(_tilesContain(trial[k] >> 16, verbTile), "every Trial draw carries the verb tile");
            assertTrue(_noRouteWithoutVerb(trial[k] >> 16, verbTile), "no detour: the verb is required");
        }
        for (uint256 i; i < 3; i++) {
            uint256[] memory pool = wc.probePoolOf(id, i);
            for (uint256 k; k < pool.length; k++) assertTrue(_noRouteWithoutVerb(pool[k] >> 16, verbTile), "probe: no detour");
        }
    }

    /// 2026-10-02 v2 (owner ruling #2): with the verb's tiles turned into walls the
    /// track has NO route to the finish — every hurdle / crate spans the route.
    function _noRouteWithoutVerb(uint256 id, uint8 verbTile) internal view returns (bool) {
        (uint8 w, uint8 h,, bytes memory t,, bytes memory st) = tm.getTrack(id);
        for (uint256 i; i < t.length; i++) if (uint8(t[i]) == verbTile) t[i] = bytes1(uint8(0x01));
        return CampaignLib.optimalTicks(w, h, t, st) == type(uint16).max;
    }

    /// Pool draws of verb worlds: tile-distinct from every rung; the packed
    /// optimal time is the jump-aware CurriculumLib bound (a LOWER bound on
    /// hurdle tracks; hurdle rows are unsolvable without the JUMP edge).
    function _checkPoolVerb(uint256[] memory pool, uint256[] memory rungs) internal view {
        assertTrue(pool.length > 0);
        for (uint256 k; k < pool.length; k++) {
            (uint8 w, uint8 h,, bytes memory t,, bytes memory st) = tm.getTrack(pool[k] >> 16);
            assertEq(uint16(pool[k]), CurriculumLib.optimalTicks(w, h, t, st), "packed optimal time");
            for (uint256 i; i < rungs.length; i++) assertTrue(keccak256(abi.encodePacked(w, h, t)) != _hash(rungs[i]));
        }
    }

    /// World 5 "Delivery" (the CARRY-verb EVENT_COUNT world, rebuilt 2026-10-03
    /// on the W1 FLOW convention, research/campaign-trials.md s23) + its
    /// WorldLoops go-live wiring (campaign-launch-runbook.md step 4): the daily
    /// registers, the wagered ghost is REFUSED in code (racing-only at launch).
    function test_build_registers_delivery_world_and_loops_wiring() public {
        WorldBuilder.BuildResult memory r = WorldBuilder.build(tm, wc);

        // ---- World 5 "Delivery": DSLOW, DLANE, DTRIAL flow lessons, not rootable ----
        (
            uint256[] memory rungs5,
            uint256 trialTrack5,
            bool rootable5,
            bool live5,
            uint32 trialBarX10_5,
            uint16 trialDnf5,
            uint16 trialMaxTicks5
        ) = wc.worldInfo(r.world5Id);
        assertEq(rungs5.length, 3, "world5 rungs: DSLOW, DLANE, DTRIAL");
        assertEq(rungs5[0], r.w5Rungs[0]);
        assertEq(rungs5[1], r.w5Rungs[1]);
        assertEq(rungs5[2], r.w5Rungs[2]);
        assertFalse(rootable5, "world5 not rootable");
        assertTrue(live5, "world5 live");
        assertEq(trialBarX10_5, 10, "legacy bar (unused: the pooled Trial is armed)");
        assertEq(trialDnf5, 100, "world5 trial dnf");
        assertEq(trialMaxTicks5, WorldBuilder.W5_MAX_TICKS, "world5 tick budget");
        for (uint256 i; i < rungs5.length; i++) {
            assertTrue(rungs5[i] != trialTrack5, "world5 trial must not be a rung");
            // every lesson carries one item and one deposit on a junction lane head
            assertEq(_count(rungs5[i], 0x90), 1, "lesson ITEM");
            assertEq(_count(rungs5[i], 0xA0), 1, "lesson DEPOT");
        }

        // the frozen creator mode is the CARRY EVENT_COUNT spec
        WorldRegistry.ModeSpec memory m = wc.worldMode(r.world5Id);
        assertEq(m.winCondition, MS_WIN_EVENT_COUNT, "world5 wins by EVENT_COUNT");
        assertEq(m.winEventClass, MS_EV_DELIVER, "world5 tallies EV_DELIVER");
        assertTrue(m.carryEnabled, "world5 carry armed");
        assertEq(m.deliverReward, int16(40), "world5 deliver reward (DREWARD)");

        // ---- WorldLoops step-4 wiring: daily registrable; wagered ghost
        //      REFUSED in code (racing-only at launch, runbook ruling) --------
        WorldLoops wl = new WorldLoops(engine, IWorldCampaignView(address(wc)), new Bytes(address(this)));
        wl.registerDaily(r.world5Id, 40, true);
        assertTrue(wl.dailyLive(r.world5Id), "W5 daily registers");
        vm.expectRevert(WorldLoops.ModeGhostUnsupported.selector);
        wl.registerWorldGhost(r.world5Id, 1, true);
        assertFalse(wl.worldGhostLive(r.world5Id), "W5 wagering stays closed");
        // the racing worlds' ghost registration is untouched by the guard
        wl.registerWorldGhost(r.world1Id, 1, true);
        assertTrue(wl.worldGhostLive(r.world1Id), "W1 ghost registers");
    }

    /// W5 / W6 on the flow convention (research/campaign-trials.md s23): per-rung
    /// probe pools of 8 FRESH family draws, a 16-draw POOLED EVENT_COUNT Trial
    /// (per race >= the event minimum, 6 of 8), every draw tile-distinct from
    /// every rung, W1 lineage retention ARMED (1 race in 8, 8 retain draws), W1
    /// sources only. Pool pins = the research twin (scratch w56/poolpins.js:
    /// keccak256 over the draws' keccak256(w, h, tiles)).
    function test_w5_w6_flow_gates() public {
        WorldBuilder.BuildResult memory r = WorldBuilder.build(tm, wc);
        (uint256[] memory rungs5,,,,,,) = wc.worldInfo(r.world5Id);
        (WorldCampaign.Gate memory g, uint256 tlen, uint16 tmult, uint8 tneed,,) = wc.gateInfo(r.world5Id);
        assertEq(g.probeMultBps, WorldBuilder.W5_MIN_DELIVERIES, "W5 per-race delivery minimum (probe)");
        assertEq(g.probeRaces, 6, "W5 probe races");
        assertEq(g.reviewRaces, 5, "W5 review races (gas lever, campaign-trials s26.9)");
        assertEq(tlen, 16, "W5 pooled Trial size");
        assertEq(tmult, WorldBuilder.W5_MIN_DELIVERIES, "W5 per-race delivery minimum (Trial)");
        assertEq(tneed, WorldBuilder.W5_TRIAL_NEED, "W5 Trial need");
        bytes32[3] memory pin5 = [
            bytes32(0xd8d42eeaf262dadd345f7a1f1f458f87306fbcb02110c6e02c3785f573c72dcc),
            0x8a50105584ea945e07a9c9621e6863904a492f90a3aba2beba5736609cf14c10,
            0xdbe00d31e8286a8cf826d47b1e54ce9180c1184e0304dabaab38eb8ab0a30be6
        ];
        for (uint256 i; i < 3; i++) {
            uint256[] memory pool = wc.probePoolOf(r.world5Id, i);
            assertEq(pool.length, 8);
            _checkEventPool(pool, rungs5);
            assertEq(_poolPin(pool), pin5[i], "W5 pool = twin");
        }
        uint256[] memory tp = wc.trialPoolOf(r.world5Id);
        _checkEventPool(tp, rungs5);
        assertEq(_poolPin(tp), 0xf149e0d8c580b71040fb6001e26a816a6c4f87d684237bea73b0978f5f8c50b5, "W5 Trial = twin");
        for (uint256 k; k < tp.length; k++) {
            assertEq(_count(tp[k] >> 16, 0x90), 1, "one item a draw");
            assertEq(_count(tp[k] >> 16, 0xA0), 1, "one deposit a draw");
        }
        (,, uint8 pe, uint8 rr, uint64 src,,) = wc.lineageOf(address(this), r.world5Id, 0);
        assertEq(pe, WorldBuilder.EV_PRIOR_EVERY, "W5: W1 lineage rehearsal armed");
        assertEq(rr, WorldBuilder.EV_RETAIN_RACES, "W5: retain() armed");
        assertEq(src, uint64(1) << r.world1Id, "W5: W1 sources");

        ContentBuilder.FarmResult memory f = ContentBuilder.buildFarm(tm, wc, r.world1Id);
        (g, tlen, tmult, tneed,,) = wc.gateInfo(f.worldId);
        assertEq(g.probeMultBps, ContentBuilder.FARM_MIN_HARVESTS, "W6 per-race harvest minimum (probe)");
        assertEq(tlen, 16, "W6 pooled Trial size");
        assertEq(tmult, ContentBuilder.FARM_MIN_HARVESTS, "W6 per-race harvest minimum (Trial)");
        assertEq(tneed, ContentBuilder.FARM_TRIAL_NEED, "W6 Trial need");
        uint256[] memory t6 = new uint256[](1);
        t6[0] = f.field;
        assertEq(_count(f.field, 0xD0), 2, "the field lesson: two plot pockets");
        uint256[] memory fp = wc.probePoolOf(f.worldId, 0);
        assertEq(fp.length, 8);
        _checkEventPool(fp, t6);
        assertEq(_poolPin(fp), 0xef928fb1a845979d5cf0a5aa192fbf12e014b8eadee2b3fc9cdd45b364981895, "W6 pool = twin");
        uint256[] memory ftp = wc.trialPoolOf(f.worldId);
        _checkEventPool(ftp, t6);
        assertEq(_poolPin(ftp), 0x9b0fdb5cc32a78f0275eabf2018d7471d7cefc0e131e3c1f56296ebc43d68d5e, "W6 Trial = twin");
        for (uint256 k; k < ftp.length; k++) assertEq(_count(ftp[k] >> 16, 0xD0), 2, "two plots a draw");
        (,, pe, rr, src,,) = wc.lineageOf(address(this), f.worldId, 0);
        assertEq(pe, ContentBuilder.FARM_PRIOR_EVERY, "W6: W1 lineage rehearsal armed");
        assertEq(rr, ContentBuilder.FARM_RETAIN_RACES, "W6: retain() armed");
        assertEq(src, uint64(1) << r.world1Id, "W6: W1 sources");
        WorldRegistry.ModeSpec memory m6 = wc.worldMode(f.worldId);
        assertEq(m6.ripenTicks, 1, "W6 ripen 1 (tend, step out, step back in)");
        assertEq(m6.harvestReward, ContentBuilder.FARM_HARVEST_REWARD);
    }

    function _count(uint256 id, uint8 b) internal view returns (uint256 n) {
        (,,, bytes memory tiles,,) = tm.getTrack(id);
        for (uint256 i; i < tiles.length; i++) if (uint8(tiles[i]) == b) n++;
    }

    function _checkEventPool(uint256[] memory pool, uint256[] memory trained) internal view {
        for (uint256 k; k < pool.length; k++) {
            bytes32 hs = _hash(pool[k] >> 16);
            for (uint256 i; i < trained.length; i++) assertTrue(hs != _hash(trained[i]), "fresh draw");
            for (uint256 m; m < k; m++) assertTrue(hs != _hash(pool[m] >> 16), "distinct draws");
        }
    }

    function _poolPin(uint256[] memory pool) internal view returns (bytes32) {
        bytes memory acc;
        for (uint256 k; k < pool.length; k++) acc = abi.encodePacked(acc, _hash(pool[k] >> 16));
        return keccak256(acc);
    }
}
