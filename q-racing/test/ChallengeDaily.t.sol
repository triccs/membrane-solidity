// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {IGBase} from "./InvertedGhost.t.sol";
import {WorldRegistry} from "../src/WorldRegistry.sol";
import {CommunityLoops} from "../src/CommunityLoops.sol";
import {InvertedGhost} from "../src/InvertedGhost.sol";
import {WorldDailyMaze} from "../src/WorldDailyMaze.sol";
import {CampaignLib} from "../src/CampaignLib.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {IWorldRegistryRead, ICampaignBuds} from "../src/CommunityCampaign.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {DailyMazeSpec, DG_NONE, DG_WORLD, DG_BRAIN} from "../src/DailyMazeSpec.sol";
import {DailySpecs} from "../script/DailySpecs.sol";

/// Exposes the leaderboard bookkeeping (enter / reserve) so the tie + prune
/// math is tested on exact times; everything else is the production contract.
contract LoopsLBHarness is CommunityLoops {
    constructor(QRaceEngine e, IWorldRegistryRead r, ICampaignBuds c, IERC20 a, IERC20 b)
        CommunityLoops(e, r, c, a, b)
    {}

    function enter(uint32 dw, uint32 day, uint8 n, uint16 steps) external {
        _lbEnter(dw, day, n, steps);
    }

    function setReserve(uint32 dw, uint32 day, uint256 r) external {
        _boards[day][dw].reserve = r;
    }
}

/// research/inverted-ghost.md §9.2 (owner rulings 2026-09-29):
///   1. CHALLENGE (open / IG) worlds get dailies: claimed with a bud from ANY
///      of the challenge's entries, on the open world's daily maze, vs the
///      IG's BRAIN ghost (DG_WORLD), paid from the open world's own pot; once
///      per wallet per day. Since 2026-10-03 entries have NO dailies of their
///      own: claimDaily(entry) IS the challenge daily (one ledger), and every
///      entry bud's post-win fee funds this pot (test/IGPhase.t.sol).
///   2. Creator options on community dailies: a TIME TARGET (multiple of the
///      day's optimal time) and a LEADERBOARD add-on on top of the flat daily.
/// NN brains (kind 2) are the primary path.
contract ChallengeDailyTest is IGBase {
    WorldDailyMaze dm;
    uint256 constant POT = 100_000;
    address eve = address(0xE7E);

    function setUp() public override {
        super.setUp();
        dm = new WorldDailyMaze(tm);
        tm.setAuthor(address(dm), true);
        dm.setRoller(address(loops), true);
        loops.setDailyMaze(dm);
    }

    /// deposit-funded, 1% per achiever, no cap, 10% per day
    function _t(uint8 ghostKind, uint16 mult) internal pure returns (WorldRegistry.DailiesTerms memory d) {
        d.enabled = true;
        d.feeAsset = 1; // BYTES
        d.claimBps = 100;
        d.budgetBps = 1_000;
        d.ghostKind = ghostKind;
        d.ghostMultBps = mult;
        d.maze = _sprint();
    }

    /// A small open daily maze (7x7, 60% open, no goo): the flows under test
    /// need a bud that FINISHES; the 11x11 style mazes are transfer tests an
    /// NN bud raised on them still often DNFs (measured with the 11x11
    /// movement style, 96 + up to 8x32 maze races: the ladder founder bud
    /// finished 2 of 3 worlds' mazes, the ring founder bud 0 of 1).
    function _sprint() internal pure returns (DailyMazeSpec memory s) {
        s.w = 7;
        s.h = 7;
        s.openPct = 60;
    }

    /// An NN pet carrying a trained Genesis founder brain (script/data/
    /// genesis-stars.json: "ladder" | "ring", kind 2) — the product path a
    /// Genesis starter takes into any world.
    function _nnPet(address who, uint32 seed) internal returns (uint256 petId) {
        petId = petNFT.mint(who);
        string memory json = vm.readFile("script/data/genesis-stars.json");
        string memory root = seed % 2 == 0 ? ".ring" : ".ladder";
        uint8 kind = uint8(vm.parseJsonUint(json, string.concat(root, ".kind")));
        string[] memory raw = vm.parseJsonStringArray(json, string.concat(root, ".words"));
        uint256[] memory words = new uint256[](raw.length);
        for (uint256 i; i < raw.length; i++) words[i] = vm.parseUint(raw[i]);
        engine.setBrainKind(petId, kind, seed);
        engine.setNNBrainWeights(petId, words);
    }

    /// `who`'s NN bud of a founder brain (15% mutation) + 16 rung races.
    function _nnBud(address who, uint32 world, uint8 slot, uint32 seed) internal {
        uint256 pet = _nnPet(who, seed);
        vm.prank(who);
        cc.budFromPet(world, slot, pet, seed);
        _train(who, world, slot, 16);
        assertGe(engine.brainKind(cc.budCarId(who, world, slot)), 2, "NN bud");
    }

    mapping(uint256 => uint32) raised;

    /// The daily maze is a TRANSFER test: a bud raised on rungs rarely
    /// finishes a fresh 11x11 maze (DEV-NOTES "dailies v2" flag 1: a bud
    /// raised ON the day's maze does). The test harness (an engine caller)
    /// trains the bud car directly on today's rolled maze of `dw`.
    function _raiseOnMaze(address who, uint32 budWorld, uint8 slot, uint32 dw, uint32 races) internal {
        (bool ok, uint256 track) = loops.rollDaily(dw);
        assertTrue(ok, "today's maze rolled");
        uint256 car = cc.budCarId(who, budWorld, slot);
        uint8 kind = engine.brainKind(car);
        uint256[] memory ids = _one(car);
        WorldRegistry.ModeSpec memory none;
        uint32 i0 = raised[car];
        for (uint32 i; i < races; i++) {
            engine.runRace(address(this), ids, track, CampaignLib.trainCfg(i0 + i, 777 + slot, kind, none));
        }
        raised[car] = i0 + races;
    }

    /// Retry the day's claim (a non-achieving run consumes nothing), training
    /// 32 more maze races between tries — the "retrain and retry" loop.
    /// Logs of the LAST attempt only are left recorded.
    function _claimUntil(address who, uint32 dw, uint32 budWorld, uint8 slot, bool challenge)
        internal
        returns (bool a, uint256 paid)
    {
        for (uint256 k; k < 8; k++) {
            vm.recordLogs();
            vm.getRecordedLogs(); // drain
            vm.prank(who);
            (a, paid) = challenge ? loops.claimChallengeDaily(dw, budWorld, slot) : loops.claimDaily(budWorld, slot);
            if (a) return (a, paid);
            _raiseOnMaze(who, budWorld, slot, dw, 32);
        }
    }

    function _boss(WorldRegistry.DailiesTerms memory d) internal returns (uint32 boss) {
        WorldRegistry.ModeSpec memory none;
        uint256 bt = _publish(carol, 23);
        vm.prank(carol);
        boss = reg.registerOpenWorldFull(bt, 400, 100, 60, "boss", none, d);
    }

    function _fund(uint32 w, uint256 amt) internal {
        vm.prank(dave);
        loops.fund(w, amt);
    }

    function _dPot(uint32 w) internal view returns (uint256 pot) {
        (,, pot,,) = loops.dailyInfo(w);
    }

    function _timed() internal returns (bool seen, uint16 ticks, uint16 target) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = keccak256("DailyTimed(address,uint32,uint32,uint16,uint16)");
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == sig) {
                (, ticks, target) = abi.decode(logs[i].data, (uint32, uint16, uint16));
                return (true, ticks, target);
            }
        }
    }

    // ===================================================== 1. challenge daily

    /// registerOpenWorldFull ACCEPTS dailies: maze required (no rungs to fall
    /// back on), tile classes validated against the OPEN world's spec. Since
    /// 2026-10-03 a bud fee + owner share are allowed (every entry bud pays
    /// them once the IG is won — the entries have no dailies of their own).
    function test_open_world_dailies_validated() public {
        WorldRegistry.ModeSpec memory none;
        uint256 bt = _publish(carol, 23);
        WorldRegistry.DailiesTerms[5] memory bad;
        for (uint256 i; i < 5; i++) bad[i] = _t(DG_WORLD, 15_000);
        bad[0].maze = _noMaze(); // an open world has no rungs: maze required
        bad[1].ownerFeeBps = 10_001; // > 100%
        bad[2].claimBps = 0; // payout params validated as on any world
        bad[3].maze = DailySpecs.shooting(); // crates undeclared in the open world's ModeSpec
        bad[4].targetMultBps = 9_999; // below the optimal time: unmeetable
        for (uint256 i; i < bad.length; i++) {
            vm.prank(carol);
            vm.expectRevert(WorldRegistry.BadDailies.selector);
            reg.registerOpenWorldFull(bt, 400, 100, 60, "boss", none, bad[i]);
        }
        WorldRegistry.DailiesTerms memory feeTerms = _t(DG_WORLD, 15_000);
        feeTerms.budFee = 100;
        feeTerms.ownerFeeBps = 1_000;
        vm.prank(carol);
        uint32 boss = reg.registerOpenWorldFull(bt, 400, 100, 60, "boss", none, feeTerms);
        assertTrue(reg.dailiesOf(boss).enabled);
        assertEq(reg.dailiesOf(boss).budFee, 100, "a challenge daily may take a (post-win) bud fee");
        assertEq(reg.dailiesOf(boss).ghostKind, DG_WORLD, "an open world's WORLD ghost = its own IG ghost");
        // the open world's pot is fundable; its daily only via an entry bud
        _fund(boss, POT);
        assertEq(_dPot(boss), POT);
        vm.prank(bob);
        vm.expectRevert(CommunityLoops.OpenWorld.selector);
        loops.claimDaily(boss, 0);
    }

    function _noMaze() internal pure returns (DailyMazeSpec memory s) {}

    /// The challenge daily: a bud from ANY entry of the IG races the open
    /// world's maze vs the IG's BRAIN ghost and is paid from the OPEN world's
    /// pot. Once per wallet per day across all entries (claimDaily(entry) is
    /// the same daily); a bud from an unrelated world is refused.
    function test_challenge_daily_any_entry_vs_ig_ghost() public {
        uint32 boss = _boss(_t(DG_WORLD, 15_000));
        InvertedGhost.GhostSpec memory s = _spec(BRAIN);
        s.sourceKind = 0; // SRC_PET: an untrained brain, a beatable boss
        s.petId = petNFT.mint(carol);
        vm.prank(carol);
        ig.postChallenge(boss, s, _terms(FEE_CDT, 0, 0));
        assertEq(loops.dailyGhostOf(boss), ig.ghostCarIdOf(boss), "the IG's BRAIN ghost");

        // two entries by different authors (entries carry no dailies of their
        // own: an entry's dailies world is the open world)
        uint256 ra = _publish(alice, 0);
        vm.prank(alice);
        uint32 entryA = _regEntry(boss, _one(ra), "A");
        uint256 rb = _publish(dave, 22);
        vm.prank(dave);
        uint32 entryB = _regEntry(boss, _one(rb), "B");
        assertEq(reg.dailiesWorld(entryA), boss, "an entry resolves to its IG world's daily");
        _fund(entryA, POT / 2); // a deposit via an entry lands in the challenge pot
        _fund(boss, POT / 2);
        assertEq(_dPot(boss), POT);
        _nnBud(bob, entryA, 0, 7);
        _nnBud(bob, entryB, 0, 9);
        _raiseOnMaze(bob, entryA, 0, boss, 96); // the CHALLENGE's maze (the open world's spec)

        uint256 b0 = bytesTok.balanceOf(bob);
        (bool a, uint256 paid) = _claimUntil(bob, boss, entryA, 0, true);
        (bool ranGhost, bool beat) = _ghostResult();
        assertTrue(ranGhost, "head-to-head vs the IG ghost");
        emit log_named_uint("challenge daily: achieved", a ? 1 : 0);
        emit log_named_uint("challenge daily: beat the IG ghost", beat ? 1 : 0);
        assertTrue(a, "the NN bud finishes the challenge maze");
        uint256 base = POT * 100 / 10_000;
        assertEq(paid, beat ? base * 15_000 / 10_000 : base, "paid from the open world's pot");
        assertEq(_dPot(boss), POT - paid);
        assertEq(bytesTok.balanceOf(bob) - b0, paid);

        // the same wallet with a bud from ANOTHER entry: the day is spent
        // (the ghost tier too, if it was paid)
        vm.prank(bob);
        (, uint256 again) = loops.claimChallengeDaily(boss, entryB, 0);
        if (beat) assertEq(again, 0, "once per wallet per day across entries");
        else assertEq(loops.dailyClaimed(loops.today(), boss, bob) ? 1 : 0, 1);

        // claimDaily(entry) IS the challenge daily: one ledger, nothing more today
        vm.prank(bob);
        (, uint256 epaid) = loops.claimDaily(entryA, 0);
        assertEq(epaid, 0, "an entry has no daily of its own");

        // a bud from a world that is not an entry of this IG is refused
        uint256 r = _publish(alice, 97);
        uint256 t = _publish(alice, 110);
        WorldRegistry.ModeSpec memory none;
        WorldRegistry.DailiesTerms memory off;
        vm.prank(alice);
        uint32 other = reg.registerWorldFull(_one(r), t, 400, 100, 60, "other", none, off, new uint16[](0), _noGate());
        vm.prank(bob);
        vm.expectRevert(CommunityLoops.NotEntryOf.selector);
        loops.claimChallengeDaily(boss, other, 0);
        vm.prank(bob);
        vm.expectRevert(CommunityLoops.NotEntryOf.selector);
        loops.claimChallengeDaily(entryA, entryA, 0); // not an open world
    }

    function _ghostResult() internal returns (bool seen, bool beat) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = keccak256("DailyGhostRun(address,uint32,uint32,uint256,bool,uint256)");
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == sig) {
                (,, beat,) = abi.decode(logs[i].data, (uint32, uint256, bool, uint256));
                return (true, beat);
            }
        }
    }

    /// A TIME_BAR IG has no car: the challenge daily runs SOLO (base tier).
    /// Unposted IG: solo too.
    function test_challenge_daily_solo_without_brain_ghost() public {
        uint32 boss = _boss(_t(DG_WORLD, 15_000));
        assertEq(loops.dailyGhostOf(boss), 0, "unposted: solo");
        uint256 r = _publish(alice, 0);
        vm.prank(alice);
        uint32 entry = _regEntry(boss, _one(r), "A");
        _fund(boss, POT);
        _nnBud(bob, entry, 0, 7);
        vm.prank(carol);
        ig.postChallenge(boss, _spec(TIME_BAR), _terms(FEE_CDT, 0, 0));
        assertEq(loops.dailyGhostOf(boss), 0, "TIME_BAR: no car");
        _raiseOnMaze(bob, entry, 0, boss, 96);
        (bool a, uint256 paid) = _claimUntil(bob, boss, entry, 0, true);
        (bool ranGhost,) = _ghostResult();
        assertFalse(ranGhost, "solo");
        assertTrue(a);
        assertEq(paid, POT * 100 / 10_000);
    }

    // ======================================================= 2a. time target

    /// The base tier only counts within targetMultBps x the day's optimal
    /// time (CampaignLib.optimalTicks on the rolled maze, ceil); the target is
    /// computed once per day and emitted with the run.
    function test_time_target_gates_the_base_tier() public {
        WorldRegistry.DailiesTerms memory loose = _t(DG_NONE, 0);
        loose.targetMultBps = 50_000; // 5x optimal
        WorldRegistry.DailiesTerms memory tight = _t(DG_NONE, 0);
        tight.targetMultBps = 10_000; // exactly optimal
        uint32 wl = _normalWorld(loose, 0);
        uint32 wt = _normalWorld(tight, 22);
        _fund(wl, POT);
        _fund(wt, POT);
        _nnBud(bob, wl, 0, 7);
        _nnBud(bob, wt, 0, 7);
        _raiseOnMaze(bob, wl, 0, wl, 96);
        _raiseOnMaze(bob, wt, 0, wt, 96);

        (bool a, uint256 paid) = _claimUntil(bob, wl, wl, 0, false);
        (bool seen, uint16 ticks, uint16 target) = _timed();
        assertTrue(seen, "DailyTimed");
        (,, uint256 maze) = dm.dailyOf(address(loops), wl, loops.today());
        assertEq(target, _expectTarget(maze, 50_000), "ceil(optimal x 5)");
        assertEq(loops.dailyTargetOf(wl, loops.today()), target);
        emit log_named_uint("loose: ticks", ticks);
        emit log_named_uint("loose: target", target);
        assertEq(a, ticks != 0 && ticks <= target, "achieved iff within the target");
        assertTrue(a, "the NN bud is inside 5x optimal");
        assertEq(paid, POT * 100 / 10_000);

        vm.recordLogs();
        vm.prank(bob);
        (a, paid) = loops.claimDaily(wt, 0);
        (, ticks, target) = _timed();
        (,, maze) = dm.dailyOf(address(loops), wt, loops.today());
        assertEq(target, _expectTarget(maze, 10_000));
        emit log_named_uint("tight: ticks", ticks);
        emit log_named_uint("tight: target", target);
        assertEq(a, ticks != 0 && ticks <= target, "achieved iff within the target");
        assertEq(paid, a ? POT * 100 / 10_000 : 0, "no finish inside the target: nothing paid");
    }

    function _expectTarget(uint256 track, uint16 mult) internal view returns (uint16) {
        (uint8 w, uint8 h,, bytes memory tiles,, bytes memory starts) = tm.getTrack(track);
        return uint16((uint256(CampaignLib.optimalTicks(w, h, tiles, starts)) * mult + 9_999) / 10_000);
    }

    function _normalWorld(WorldRegistry.DailiesTerms memory d, uint256 flip) internal returns (uint32 w) {
        WorldRegistry.ModeSpec memory none;
        uint256 r = _publish(alice, flip);
        uint256 t = _publish(alice, flip == 0 ? 21 : 136);
        vm.prank(alice);
        w = reg.registerWorldFull(_one(r), t, 400, 100, 60, "timed", none, d, new uint16[](0), _noGate());
    }

    /// Option validation: target 0 or 1.00x..5.00x, racing worlds only;
    /// leaderboard share 1..50% of the budget with top 1..10 (both or neither),
    /// racing worlds only.
    function test_options_validated() public {
        WorldRegistry.ModeSpec memory none;
        uint256 r = _publish(alice, 0);
        uint256 t = _publish(alice, 22);
        WorldRegistry.DailiesTerms[7] memory bad;
        for (uint256 i; i < 7; i++) bad[i] = _t(DG_NONE, 0);
        bad[0].targetMultBps = 9_999;
        bad[1].targetMultBps = 50_001;
        bad[2].lbShareBps = 1_000; // no N
        bad[3].lbTopN = 3; // no share
        bad[4].lbShareBps = 5_001;
        bad[4].lbTopN = 3;
        bad[5].lbShareBps = 1_000;
        bad[5].lbTopN = 11;
        bad[6].lbShareBps = 1_000; // EVENT_COUNT below
        bad[6].lbTopN = 3;
        for (uint256 i; i < 6; i++) {
            vm.prank(alice);
            vm.expectRevert(WorldRegistry.BadDailies.selector);
            reg.registerWorldFull(_one(r), t, 400, 100, 60, "x", none, bad[i], new uint16[](0), _noGate());
        }
        // EVENT_COUNT (farm) worlds: no time target, no leaderboard
        WorldRegistry.ModeSpec memory farm;
        farm.winCondition = 2;
        farm.winEventClass = 2; // EV_HARVEST
        farm.harvestReward = 1;
        farm.tileClasses = hex"d0";
        WorldRegistry.DailiesTerms memory f = _t(DG_NONE, 0);
        f.maze = DailySpecs.farm();
        WorldRegistry.DailiesTerms memory ft = f;
        vm.prank(alice);
        reg.registerWorldFull(_one(r), t, 400, 100, 40, "farm", farm, f, new uint16[](0), _noGate()); // plain: fine
        f.targetMultBps = 20_000;
        vm.prank(alice);
        vm.expectRevert(WorldRegistry.BadDailies.selector);
        reg.registerWorldFull(_one(r), t, 400, 100, 40, "farm", farm, f, new uint16[](0), _noGate());
        ft = _t(DG_NONE, 0);
        ft.maze = DailySpecs.farm();
        ft.lbShareBps = 1_000;
        ft.lbTopN = 3;
        vm.prank(alice);
        vm.expectRevert(WorldRegistry.BadDailies.selector);
        reg.registerWorldFull(_one(r), t, 400, 100, 40, "farm", farm, ft, new uint16[](0), _noGate());
        // valid: 1.5x target + 20% for the top 3, stored
        WorldRegistry.DailiesTerms memory ok = _t(DG_NONE, 0);
        ok.targetMultBps = 15_000;
        ok.lbShareBps = 2_000;
        ok.lbTopN = 3;
        vm.prank(alice);
        uint32 w = reg.registerWorldFull(_one(r), t, 400, 100, 60, "ok", none, ok, new uint16[](0), _noGate());
        WorldRegistry.DailiesTerms memory got = reg.dailiesOf(w);
        assertEq(got.targetMultBps, 15_000);
        assertEq(got.lbShareBps, 2_000);
        assertEq(got.lbTopN, 3);
    }

    // ===================================================== 2b. leaderboard

    /// The leaderboard is an ADD-ON: the day's budget is fixed at the first
    /// achiever, lbShareBps of it is carved out of the pot for the top N, and
    /// the flat daily keeps paying achievers from the rest. After the day
    /// closes the top N pull their place; after LB_CLAIM_DAYS the unclaimed
    /// reserve (unfilled places) rolls back to the pot.
    function test_leaderboard_on_top_of_flat_daily() public {
        WorldRegistry.DailiesTerms memory d = _t(DG_NONE, 0);
        d.lbShareBps = 2_000; // 20% of the day's budget
        d.lbTopN = 3;
        uint32 w = _normalWorld(d, 0);
        _fund(w, POT);
        _nnBud(bob, w, 0, 7);
        _nnBud(alice, w, 0, 11);
        uint32 day = loops.today();
        uint256 supply0 = bytesTok.totalSupply();
        _raiseOnMaze(bob, w, 0, w, 96);
        _raiseOnMaze(alice, w, 0, w, 96);

        (bool a, uint256 paid) = _claimUntil(bob, w, w, 0, false);
        assertTrue(a, "bob finishes");
        uint256 budget = POT * 1_000 / 10_000; // 10_000
        uint256 reserve = budget * 2_000 / 10_000; // 2_000
        (uint256 res,,,,) = loops.leaderboardOf(w, day);
        assertEq(res, reserve, "20% of the budget reserved");
        // the flat daily still pays: 1% of the pot left after the carve-out
        assertEq(paid, (POT - reserve) * 100 / 10_000, "flat daily pays achievers");
        assertEq(loops.dayBudgetLeft(day, w), budget - reserve - paid);
        assertEq(_dPot(w), POT - reserve - paid);

        (bool a2,) = _claimUntil(alice, w, w, 0, false);
        emit log_named_uint("bob's time", loops.lbKey(day, w, bob));
        emit log_named_uint("alice's time", loops.lbKey(day, w, alice));
        (,,, uint32[] memory keys, uint16[] memory counts) = loops.leaderboardOf(w, day);
        assertEq(keys.length, a2 ? (loops.lbKey(day, w, alice) == loops.lbKey(day, w, bob) ? 1 : 2) : 1);
        assertEq(counts[0], a2 && keys.length == 1 ? 2 : 1);

        // not before the day closes
        vm.prank(bob);
        vm.expectRevert(CommunityLoops.DayNotClosed.selector);
        loops.claimLeaderboard(w, day);

        vm.warp(block.timestamp + 1 days);
        uint256 shareB = loops.lbShareOf(w, day, bob);
        uint256 shareA = loops.lbShareOf(w, day, alice);
        assertGt(shareB, 0, "bob placed");
        // 3 places, <= 2 wallets: at least one place is unfilled
        assertEq(shareB + shareA <= reserve * 2 / 3, true);
        uint256 b0 = bytesTok.balanceOf(bob);
        vm.prank(bob);
        assertEq(loops.claimLeaderboard(w, day), shareB);
        assertEq(bytesTok.balanceOf(bob) - b0, shareB);
        vm.prank(bob);
        vm.expectRevert(CommunityLoops.NothingToClaim.selector);
        loops.claimLeaderboard(w, day);
        vm.prank(dave); // not on the board
        vm.expectRevert(CommunityLoops.NothingToClaim.selector);
        loops.claimLeaderboard(w, day);

        // sweep: not inside the claim window; then the rest rolls back
        vm.expectRevert(CommunityLoops.DayNotClosed.selector);
        loops.sweepLeaderboard(w, day);
        vm.warp(block.timestamp + 7 days);
        uint256 pot0 = _dPot(w);
        uint256 back = loops.sweepLeaderboard(w, day);
        assertEq(back, reserve - shareB, "unclaimed places roll back");
        assertEq(_dPot(w), pot0 + back);
        vm.prank(alice);
        vm.expectRevert(CommunityLoops.Swept.selector);
        loops.claimLeaderboard(w, day);
        assertEq(bytesTok.totalSupply(), supply0, "never minted");
    }

    /// Tie + prune math on exact times (harness exposes the bookkeeping):
    /// top 3, reserve 9_000 = 3 places of 3_000.
    function test_leaderboard_ties_split_and_prune() public {
        LoopsLBHarness h = new LoopsLBHarness(
            engine, IWorldRegistryRead(address(reg)), ICampaignBuds(address(cc)), IERC20(address(cdt)), IERC20(address(bytesTok))
        );
        WorldRegistry.DailiesTerms memory d = _t(DG_NONE, 0);
        d.lbShareBps = 1_000;
        d.lbTopN = 3;
        uint32 w = _normalWorld(d, 0);
        uint32 day = 7;
        h.setReserve(w, day, 9_000);
        address[5] memory who = [alice, bob, carol, dave, eve];
        // times: alice 30, bob 25, carol 30, dave 40, eve 30
        uint16[5] memory ts = [uint16(30), 25, 30, 40, 30];
        for (uint256 i; i < 5; i++) {
            vm.prank(who[i]);
            h.enter(w, day, 3, ts[i]);
        }
        // bob 1st alone (3_000); alice/carol/eve tie for places 2-3 (6_000 / 3)
        assertEq(h.lbShareOf(w, day, bob), 3_000);
        assertEq(h.lbShareOf(w, day, alice), 2_000);
        assertEq(h.lbShareOf(w, day, carol), 2_000);
        assertEq(h.lbShareOf(w, day, eve), 2_000);
        assertEq(h.lbShareOf(w, day, dave), 0, "pruned: 4 wallets ahead");
        (,,, uint32[] memory keys, uint16[] memory counts) = h.leaderboardOf(w, day);
        assertEq(keys.length, 2, "only reachable times are stored");
        assertEq(keys[0], 25);
        assertEq(keys[1], 30);
        assertEq(counts[1], 3);

        // a re-run only counts if it improves: dave 40 -> 20 takes 1st
        vm.prank(dave);
        h.enter(w, day, 3, 45); // worse than his best: ignored
        vm.prank(dave);
        h.enter(w, day, 3, 20);
        assertEq(h.lbShareOf(w, day, dave), 3_000);
        assertEq(h.lbShareOf(w, day, bob), 3_000, "2nd place");
        assertEq(h.lbShareOf(w, day, alice), 1_000, "three-way tie for the last place");
        // eve improves 30 -> 25: ties bob for 2nd-3rd; the 30s drop out
        vm.prank(eve);
        h.enter(w, day, 3, 25);
        assertEq(h.lbShareOf(w, day, bob), 3_000);
        assertEq(h.lbShareOf(w, day, eve), 3_000);
        assertEq(h.lbShareOf(w, day, alice), 0);
        (,,, keys, counts) = h.leaderboardOf(w, day);
        assertEq(keys.length, 2, "20, 25 (30 pruned)");
        assertEq(counts[1], 2);
        // the shares never exceed the reserve
        uint256 sum;
        for (uint256 i; i < 5; i++) sum += h.lbShareOf(w, day, who[i]);
        assertLe(sum, 9_000);
        assertEq(sum, 9_000);
    }
}
