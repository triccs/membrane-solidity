// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IGBase} from "./InvertedGhost.t.sol";
import {InvertedGhost} from "../src/InvertedGhost.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {WorldRegistry} from "../src/WorldRegistry.sol";
import {CampaignLib} from "../src/CampaignLib.sol";
import {TrackData} from "../script/TrackData.sol";
import {SCRIPTED_KIND} from "../src/QRaceBase.sol";
import {ReplayLog} from "./ReplayLog.sol";
import {Workshop} from "../src/Workshop.sol";

/// Builds postChallenge calldata outside the (stack-heavy) test contract.
contract PostEncoder {
    function post(uint32 world, bytes calldata script, uint16 multipleBps) external pure returns (bytes memory) {
        InvertedGhost.GhostSpec memory s;
        s.kind = 1; // SCRIPTED
        s.script = script;
        s.multipleBps = multipleBps;
        InvertedGhost.Terms memory t;
        return abi.encodeCall(InvertedGhost.postChallenge, (world, s, t));
    }

    function twinfork() external pure returns (uint8, uint8, bytes memory) {
        return TrackData.TWINFORK();
    }
}

/// SCRIPTED ghosts (research/inverted-ghost.md §3, §5b, research/rules-modules.md §6):
/// the poster's move script is validated ONCE at posting (legal AND finishes,
/// solo, on the trial under the world's ModeSpec/rules), recorded with its
/// finish time, and registered as the engine's scripted car under the
/// "IG.ghost" id (replays/UIs). Owner ruling 2026-09-28: the ghost trial does
/// NOT race it — the difficulty is the poster's MULTIPLE of the script's time,
/// scored per race (every one of the 8 SOLO races within ceil(ticks * M)),
/// which under no contact is exactly "beat the ghost 8/8" at M = 1.00x.
///
/// Trial track: TWINFORK (2 starts, 13x13): a start corridor runs RIGHT to
/// column 11, then 3 cells DOWN (top start) or UP (bottom start) to the finish
/// at (11, 6). Actions: 0 up, 1 down, 2 left, 3 right; wall bumps are legal.
contract IGScriptedTest is IGBase {
    uint256 twin;     // TWINFORK published by carol (the scripted-ghost trial)
    uint32 openS;     // carol's open world on it
    bytes top;        // RIGHT x10, DOWN x3
    bytes bottom;     // RIGHT x10, UP x3
    bytes fastGhost;  // whichever of top/bottom finishes solo (the validated start)
    bytes otherSide;  // the mirror path (the other start)
    PostEncoder enc;

    function setUp() public override {
        super.setUp();
        enc = new PostEncoder();
        (uint8 w, uint8 h, bytes memory tiles) = enc.twinfork();
        vm.prank(carol);
        uint256 idx = shop.publish(w, h, tiles, bytes32("twin"));
        (Workshop.Entry memory e,) = shop.get(idx);
        twin = e.trackId;
        vm.prank(carol);
        openS = reg.registerOpenWorld(twin, 400, 100, 60, "Carol's script");
        top = bytes.concat(_rep(3, 10), _rep(1, 3));
        bottom = bytes.concat(_rep(3, 10), _rep(0, 3));
        if (_finishes(top)) {
            fastGhost = top;
            otherSide = bottom;
        } else {
            fastGhost = bottom;
            otherSide = top;
        }
    }

    function _finishes(bytes memory script) internal view returns (bool fin) {
        (, fin,,) = engine.validateScript(twin, script, _cfg());
    }

    function _rep(uint8 a, uint256 n) internal pure returns (bytes memory s) {
        s = new bytes(n);
        for (uint256 i; i < n; i++) s[i] = bytes1(a);
    }

    function _cfg() internal pure returns (QRaceEngine.RaceCfg memory) {
        WorldRegistry.ModeSpec memory none;
        return CampaignLib.trialCfg(60, 0, 0, none);
    }

    function _postScript(uint32 world, bytes memory script) internal {
        _postRaw(enc.post(world, script, 10_000)); // 1.00x: the script's own time
    }

    /// Post pre-encoded calldata as carol (encode BEFORE vm.expectRevert, so
    /// the expected revert applies to this call, not the encoder's).
    function _postRaw(bytes memory data) internal {
        vm.prank(carol);
        (bool ok, bytes memory ret) = address(ig).call(data);
        if (!ok) {
            assembly ("memory-safe") { revert(add(ret, 0x20), mload(ret)) }
        }
    }

    function _entryOn(uint32 world, address who, uint256 flipIdx) internal returns (uint32 entry) {
        uint256 r = _publish(who, flipIdx);
        vm.prank(who);
        entry = _regEntry(world, _one(r), "curriculum");
        ig.enroll(entry);
    }

    // ------------------------------------------------------------------ post
    function test_post_scripted_ghost_validates_records_and_registers() public {
        uint16 ticks = _checkFast();
        bytes memory script = bytes.concat(fastGhost, hex"ff", _rep(5, 20)); // + a duel stream
        _postScript(openS, script);
        _checkPosted(script);
        (uint16 gt, uint16 par) = ig.scriptedGhostTicks(openS);
        assertEq(gt, ticks, "finish time recorded at posting");
        assertGt(par, 0);
        assertLe(par, gt);
        (uint16 best, uint16 mult, uint16 bar) = ig.ghostDifficulty(openS);
        assertEq(best, gt, "SCRIPTED best time = the validated script time");
        assertEq(mult, 10_000);
        assertEq(bar, gt, "1.00x: every race must match the script");
        // immutable: no re-post
        bytes memory again = enc.post(openS, script, 10_000);
        vm.expectRevert(InvertedGhost.AlreadyPosted.selector);
        _postRaw(again);
    }

    function _checkFast() internal view returns (uint16 ticks) {
        bool legal;
        bool fin;
        (legal, fin, ticks,) = engine.validateScript(twin, fastGhost, _cfg());
        assertTrue(legal && fin, "the fast path is a legal finishing script");
    }

    function _checkPosted(bytes memory script) internal view {
        (bool posted, uint8 kind, uint256 gid) = ig.ghostOf(openS);
        assertTrue(posted);
        assertEq(kind, SCRIPTED);
        assertEq(gid, ig.ghostCarIdOf(openS), "IG.ghost keccak id");
        assertEq(engine.brainKind(gid), SCRIPTED_KIND, "engine scripted car (kind 255)");
        assertEq(engine.scriptOf(gid), script, "script (incl. duel stream) stored verbatim");
    }

    function test_illegal_or_unfinished_script_rejected() public {
        // tick 1 plays move+FIRE with no crate in the cone: outside the legal set
        bytes memory d = enc.post(openS, bytes.concat(hex"07", fastGhost), 10_000);
        vm.expectRevert(abi.encodeWithSelector(InvertedGhost.IllegalScript.selector, uint16(1)));
        _postRaw(d);
        // legal but never reaches the finish
        d = enc.post(openS, _rep(3, 5), 10_000);
        vm.expectRevert(InvertedGhost.ScriptNoFinish.selector);
        _postRaw(d);
        // longer than the world's tick budget (60) is not legal
        d = enc.post(openS, bytes.concat(_rep(2, 58), fastGhost), 10_000);
        vm.expectRevert();
        _postRaw(d);
        // the multiple: < 1.00x of the script is rejected, as is a bar at/over
        // the 60-tick budget (13-tick script: 4.62x -> 61 ticks)
        (,, uint16 t,) = engine.validateScript(twin, fastGhost, _cfg());
        d = enc.post(openS, fastGhost, 9_999);
        vm.expectRevert(abi.encodeWithSelector(InvertedGhost.InsaneMultiple.selector, uint16(9_999), t));
        _postRaw(d);
        uint16 over = uint16((uint256(60) * 10_000 + t - 1) / t);
        d = enc.post(openS, fastGhost, over);
        vm.expectRevert(abi.encodeWithSelector(InvertedGhost.InsaneMultiple.selector, over, t));
        _postRaw(d);
        // nothing was posted: the world still takes a valid script
        _postScript(openS, fastGhost);
        (bool posted,,) = ig.ghostOf(openS);
        assertTrue(posted);
    }

    // ------------------------------------------------ multiple of script time
    /// A bud trained only as far as the entry's probe gate asks (the trial is
    /// LOCKED until every rung graduated, 2026-10-04) against the fast
    /// scripted ghost at 1.00x: it cannot
    /// finish every race within the script's time — no certification, the pot
    /// stays live.
    function test_bud_loses_to_fast_scripted_ghost() public {
        _postScript(openS, fastGhost);
        uint32 entry = _entryOn(openS, alice, 0);
        uint256 pet = petNFT.mint(bob); // empty brain
        vm.prank(bob);
        cc.budFromPet(entry, 0, pet, 1);
        _graduate(bob, entry, 0); // trained only as far as the entry's gate asks
        (uint32 wins, bool cert) = _ghostTrial(bob, entry, 0);
        emit log_named_uint("gate-minimum bud races within the script time /8", wins);
        assertFalse(cert, "a bud that cannot beat the script does not certify");
        assertLt(wins, cc.TRIAL_RACES());
        assertTrue(ig.isLive(openS));
    }

    /// A bud raised on the trial geometry against a SLOW script (30 wall-bump
    /// stalls, then a path that finishes from either start) at 1.00x: every
    /// race beats the script's time -> certifies and wins the challenge. The
    /// trial is SOLO (the script car is never raced: 1 car in every race).
    function test_bud_beats_slow_scripted_ghost() public {
        _postScript(openS, _slow());
        (uint16 gt,) = ig.scriptedGhostTicks(openS);
        emit log_named_uint("slow ghost finish ticks", gt);
        uint32 entry = _entryOn(openS, alice, 0);
        uint256 pet = _pet(bob, twin, 160); // raised on the trial geometry off-campaign
        vm.prank(bob);
        cc.budFromPet(entry, 0, pet, 9);
        _graduate(bob, entry, 0); // the entry's mandatory gate opens the trial
        bytes32 g0 = _ghostHash(openS);
        (uint32 wins, bool cert) = _ghostTrial(bob, entry, 0);
        emit log_named_uint("raised bud races within the slow script time /8", wins);
        assertTrue(cert, "the bud beats the scripted ghost");
        assertEq(wins, cc.TRIAL_RACES());
        (,,, uint8 numCars,,,,,) = engine.getLastRace(bob);
        assertEq(numCars, 1, "solo: the scripted car is not raced");
        assertEq(_winnerOf(openS), entry, "the certifying entry wins the challenge");
        assertEq(_ghostHash(openS), g0, "the script never changes");
    }

    /// The KNOB: the same near-perfect (fast, 13-tick) script that no bud can
    /// match at 1.00x becomes beatable at a looser multiple — 3.00x = a 39-tick
    /// per-race bar — for a bud raised on the trial geometry.
    function test_multiple_makes_fast_script_beatable() public {
        _postRaw(enc.post(openS, fastGhost, 30_000));
        (uint16 best,, uint16 bar) = ig.ghostDifficulty(openS);
        assertEq(bar, best * 3, "3.00x of the script time");
        uint32 entry = _entryOn(openS, alice, 0);
        uint256 pet = _pet(bob, twin, 160);
        vm.prank(bob);
        cc.budFromPet(entry, 0, pet, 9);
        _graduate(bob, entry, 0); // the entry's mandatory gate opens the trial
        (uint32 wins, bool cert) = _ghostTrial(bob, entry, 0);
        emit log_named_uint("raised bud races within 3.00x of the fast script /8", wins);
        assertTrue(cert, "a looser multiple of the same script certifies");
    }

    function _ghostHash(uint32 world) internal view returns (bytes32) {
        uint256 ghost = ig.ghostCarIdOf(world);
        return keccak256(abi.encode(_brainHash(ghost), engine.scriptOf(ghost)));
    }

    function _slow() internal pure returns (bytes memory) {
        return bytes.concat(_rep(2, 30), _rep(3, 10), _rep(1, 3), _rep(0, 3));
    }

    function _winnerOf(uint32 world) internal view returns (uint32 entry) {
        (,,,,,,,, entry,,,) = ig.challengeInfo(world);
    }

    // ------------------------------------------------------------ duel stream
    /// The ghost's authored DUEL stream (after 0xFF) is honoured by the ENGINE
    /// wherever contact is on (engine mechanism; the IG trial no longer races
    /// a script at all since 2026-09-28): at the finish cell the IG ghost meets a probe
    /// scripted car coming the other way; in Lane Blotto split 5 (3,1,2) takes
    /// two lanes off split 7 (6,0,0) every round, so the side streaming 5 wins
    /// EVERY contention — and swapping the streams (a second challenge whose
    /// ghost streams 7) flips every one. (The ghost TRIAL itself is no-contact
    /// since 2026-09-28 — test_ghost_trial_is_no_contact — so there the stream
    /// is inert; this pins the engine mechanism with contact explicitly on.)
    function test_duel_stream_honored() public {
        _postScript(openS, bytes.concat(fastGhost, hex"ff", _rep(5, 30)));
        vm.prank(carol);
        uint32 open2 = reg.registerOpenWorld(twin, 400, 100, 60, "Carol's script 2");
        _postScript(open2, bytes.concat(fastGhost, hex"ff", _rep(7, 30)));

        uint256 probe7 = uint256(keccak256("IGScripted.probe7"));
        uint256 probe5 = uint256(keccak256("IGScripted.probe5"));
        engine.registerScriptedCar(probe7, bytes.concat(otherSide, hex"ff", _rep(7, 30)));
        engine.registerScriptedCar(probe5, bytes.concat(otherSide, hex"ff", _rep(5, 30)));

        uint256 seenA = _duels(ig.ghostCarIdOf(openS), probe7, 0); // ghost (idx 0) must win all
        uint256 seenB = _duels(ig.ghostCarIdOf(open2), probe5, 1); // probe (idx 1) must win all
        emit log_named_uint("contentions (ghost streams 5)", seenA);
        emit log_named_uint("contentions (ghost streams 7)", seenB);
        assertGt(seenA, 0, "no contention seen");
        assertGt(seenB, 0, "no contention seen");
    }

    function _duels(uint256 ghost, uint256 probe, uint8 winner) internal returns (uint256 seen) {
        uint256[] memory ids = new uint256[](2);
        ids[0] = ghost;
        ids[1] = probe;
        WorldRegistry.ModeSpec memory none;
        for (uint32 seed = 1; seed < 24; seed++) {
            QRaceEngine.RaceCfg memory cfg = CampaignLib.ghostTrialCfg(20, false, seed, none);
            cfg.noContactTiles = 0; // contact ON (the ghost trial's own cfg has none)
            vm.recordLogs();
            engine.runRace(address(this), ids, twin, cfg);
            (,,, bytes memory rps) = ReplayLog.last(vm.getRecordedLogs());
            for (uint256 e; e + 3 <= rps.length; e += 3) {
                assertEq(uint8(rps[e + 1]) & 0x7F, winner, "authored duel stream ignored");
                seen++;
            }
        }
    }

    /// The ghost trial is NO-CONTACT (research/inverted-ghost.md §10): the same
    /// head-on pairing as test_duel_stream_honored under the ghost trial's own
    /// cfg sees ZERO contentions, and a scripted ghost therefore finishes at
    /// exactly its validated solo time whatever its duel stream — it cannot be
    /// derailed by a lost duel, and its stream cannot block the challenger.
    function test_ghost_trial_is_no_contact() public {
        _postScript(openS, bytes.concat(fastGhost, hex"ff", _rep(5, 30)));
        (uint16 gt,) = ig.scriptedGhostTicks(openS);
        uint256 probe = uint256(keccak256("IGScripted.probeNC"));
        engine.registerScriptedCar(probe, bytes.concat(otherSide, hex"ff", _rep(7, 30)));
        uint256[] memory ids = new uint256[](2);
        ids[0] = probe;
        ids[1] = ig.ghostCarIdOf(openS);
        WorldRegistry.ModeSpec memory none;
        uint256 finishedAtValidated;
        for (uint32 seed = 1; seed < 24; seed++) {
            QRaceEngine.RaceCfg memory cfg = CampaignLib.ghostTrialCfg(60, false, seed, none);
            assertEq(cfg.noContactTiles, CampaignLib.GHOST_NO_CONTACT_TILES);
            vm.recordLogs();
            engine.runRace(address(this), ids, twin, cfg);
            (,,, bytes memory rps) = ReplayLog.last(vm.getRecordedLogs());
            assertEq(rps.length, 0, "a ghost trial race had a contention");
            // the ghost (idx 1) runs its script undisturbed from whichever start
            // it drew: whenever it finishes, it finishes at its validated time
            (,,,,,,, uint16[] memory st, bytes memory fin) = engine.getLastRace(address(this));
            if (uint8(fin[1]) != 0) {
                assertEq(st[1], gt, "scripted ghost disturbed");
                finishedAtValidated++;
            }
        }
        assertGt(finishedAtValidated, 0, "the ghost finished at its validated time");
    }
}
