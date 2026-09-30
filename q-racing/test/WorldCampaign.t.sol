// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {WorldRegistry} from "../src/WorldRegistry.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TrackData} from "../script/TrackData.sol";
import {CurriculumLib} from "../src/CurriculumLib.sol";

contract WorldCampaignTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    PetNFT petNFT;
    WorldCampaign wc;
    MockCDT cdt;
    address constant REV = address(0xD15); // revenue distributor sink
    uint256 rung; // rookie track, the world's single curriculum rung
    uint256 trialTrack; // ROOKIE with the goo cell paved: never-trained BY TILES,
        // easy enough that a raised tabular bud certifies (the pass path)
    uint32 w1; // rootable entry world
    uint32 w2; // non-rootable (buds must come from certified buds)
    uint256 petId;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        petNFT = new PetNFT(address(this));
        cdt = new MockCDT();
        wc = new WorldCampaign(engine, IPetNFTView(address(petNFT)), IERC20(address(cdt)), REV);
        engine.setCaller(address(wc), true);
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        rung = tm.addTrack(w, h, tiles);
        // the trial must differ from every rung BY TILES (the 2026-09-30 tile
        // guard): ROOKIE with its goo cell paved — the same easy layout.
        bytes memory t2 = bytes.concat(tiles);
        t2[3 * 9 + 5] = bytes1(uint8(0x10));
        trialTrack = tm.addTrack(w, h, t2);
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = rung;
        w1 = wc.registerWorld(rungs, trialTrack, true);
        w2 = wc.registerWorld(rungs, trialTrack, false);
        petId = petNFT.mint(address(this));
        // Fund + approve the test contract for the 1-CDT-per-budding fee (every
        // _bud path collects it). Plenty for all buds across the existing tests.
        cdt.mint(address(this), 1000e18);
        cdt.approve(address(wc), type(uint256).max);
    }

    function _raise(uint32 world, uint8 slot, uint32 races) internal {
        for (uint32 done; done < races; done += 16) {
            wc.train(world, slot, 0, 16);
        }
    }

    function test_bud_raise_trial_branch() public {
        // root a bud from the owned pet
        wc.budFromPet(w1, 0, petId, 4242);
        (bool exists,, uint32 races,, uint256 carId) = wc.budInfo(address(this), w1, 0);
        assertTrue(exists);
        assertEq(races, 0);
        assertEq(carId, wc.budCarId(address(this), w1, 0));

        // uncertified buds cannot bear children
        vm.expectRevert(WorldCampaign.SourceNotCertified.selector);
        wc.budFromBud(w2, 0, w1, 0, 7);

        // raise through the rung (the sims' rookie budget), then certify
        _raise(w1, 0, 240);
        (, uint32 mean, ) = _trial(w1, 0);
        assertLe(mean, wc.TRIAL_BAR_X10(), "raised tabular bud certifies on the easy trial");
        (, bool certified,,,) = wc.budInfo(address(this), w1, 0);
        assertTrue(certified);

        // the plasticity guard: certified buds never train again
        vm.expectRevert(WorldCampaign.BudIsCertified.selector);
        wc.train(w1, 0, 0, 1);

        // evolution flows through Trials: the certified bud roots world 2
        wc.budFromBud(w2, 3, w1, 0, 9001);
        (bool e2, bool c2, uint32 r2,,) = wc.budInfo(address(this), w2, 3);
        assertTrue(e2);
        assertFalse(c2);
        assertEq(r2, 0);
    }

    function _trial(uint32 world, uint8 slot) internal returns (bool ok, uint32 meanX10, bool cert) {
        (meanX10, cert) = wc.trial(world, slot);
        ok = true;
    }

    function test_guards_and_rebirth() public {
        // rootable gate
        vm.expectRevert(WorldCampaign.BadWorld.selector);
        wc.budFromPet(w2, 0, petId, 1);
        // ownership gate
        address stranger = address(0xBEEF);
        vm.prank(stranger);
        vm.expectRevert(WorldCampaign.NotYourPet.selector);
        wc.budFromPet(w1, 0, petId, 1);
        // slot bounds
        vm.expectRevert(WorldCampaign.BadSlot.selector);
        wc.budFromPet(w1, 9, petId, 1);
        // trial track must not be a rung (the tile guard refuses it first)
        uint256[] memory badRungs = new uint256[](1);
        badRungs[0] = trialTrack;
        vm.expectRevert(abi.encodeWithSelector(CurriculumLib.DuplicateTiles.selector, trialTrack));
        wc.registerWorld(badRungs, trialTrack, true);

        // rebirth overwrites: races reset, certified cleared
        wc.budFromPet(w1, 0, petId, 4242);
        wc.train(w1, 0, 0, 8);
        (,, uint32 races,,) = wc.budInfo(address(this), w1, 0);
        assertEq(races, 8);
        wc.budFromPet(w1, 0, petId, 4243);
        (,, uint32 races2,,) = wc.budInfo(address(this), w1, 0);
        assertEq(races2, 0);

        // delete frees the slot; training a deleted bud reverts
        wc.deleteBud(w1, 0);
        vm.expectRevert(WorldCampaign.NoBud.selector);
        wc.train(w1, 0, 0, 1);
        (bool exists,,,,) = wc.budInfo(address(this), w1, 0);
        assertFalse(exists);

        // train cap
        wc.budFromPet(w1, 1, petId, 5);
        vm.expectRevert(WorldCampaign.TooManyRaces.selector);
        wc.train(w1, 1, 0, 17);
    }

    // ---- ruled budding fee (1 CDT per budding, owner ruling 2026-09-05) -----

    /// A bud collects exactly BUD_CDT_FEE (1 CDT), routed to the RevenueDistributor.
    function test_bud_collects_cdt() public {
        assertEq(cdt.balanceOf(REV), 0);
        wc.budFromPet(w1, 0, petId, 4242);
        assertEq(cdt.balanceOf(REV), wc.BUD_FEE(), "one budding = 1 CDT");
    }

    /// Rebirth IS a budding — it re-enters _bud, so it pays the fee AGAIN.
    function test_rebirth_collects_again() public {
        wc.budFromPet(w1, 0, petId, 4242);
        wc.budFromPet(w1, 0, petId, 4243); // rebirth into the occupied slot
        assertEq(cdt.balanceOf(REV), 2 * wc.BUD_FEE(), "rebirth pays the fee too");
    }

    /// budFromBud also pays — every _bud path is charged. Certify first, then
    /// branch and check a THIRD fee landed (root + branch = 2 across the flow).
    function test_budFromBud_collects_cdt() public {
        wc.budFromPet(w1, 0, petId, 4242);   // fee #1
        _raise(w1, 0, 240);
        wc.trial(w1, 0);                      // Trials are FREE — no fee
        (, bool certified,,,) = wc.budInfo(address(this), w1, 0);
        assertTrue(certified);
        assertEq(cdt.balanceOf(REV), wc.BUD_FEE(), "trial charged nothing");
        wc.budFromBud(w2, 3, w1, 0, 9001);   // fee #2
        assertEq(cdt.balanceOf(REV), 2 * wc.BUD_FEE(), "budFromBud pays the fee");
    }

    /// Without CDT approval the budding reverts (no free buds).
    function test_bud_no_approval_reverts() public {
        address alice = address(0xA11CE);
        uint256 alicePet = petNFT.mint(alice);
        cdt.mint(alice, 100e18);   // alice HAS CDT but never approves wc
        vm.prank(alice);
        vm.expectRevert();         // MockCDT InsufficientAllowance
        wc.budFromPet(w1, 0, alicePet, 1);
    }

    // ======================================================================
    //  L2 step 4: creator ModeSpec worlds + the CARRY verb (EVENT_COUNT)
    // ======================================================================

    uint8 constant WALL = 0x11;
    uint8 constant ROAD = 0x10;
    uint8 constant START = 0x18;
    uint8 constant FIN = 0x14;
    uint8 constant ITEM = 0x90;   // TileTable.PICKUP_ITEM
    uint8 constant DEPOT = 0xA0;  // TileTable.BELT (deposit-on-route)

    function _set(bytes memory t, uint256 w, uint256 x, uint256 y, uint8 b) internal pure {
        t[y * w + x] = bytes1(b);
    }

    /// A tiny 1-wide carry corridor: START, ITEM, DEPOT, ITEM, FIN top->bottom
    /// (3x6). Driving down auto-picks-up then auto-drops (EV_DELIVER). Trivial
    /// enough that a lightly-trained tabular bud delivers through wc.train/trial.
    function _corridor() internal returns (uint256 id) {
        return _corridorN(6);
    }

    /// h == 7 adds one road cell before the finish: the trial twin, same
    /// deliveries, DIFFERENT tiles (the 2026-09-30 tile guard).
    function _corridorN(uint8 h) internal returns (uint256 id) {
        uint8 w = 3;
        bytes memory t = new bytes(uint256(w) * h);
        for (uint256 i; i < t.length; i++) t[i] = bytes1(WALL);
        _set(t, w, 1, 1, START);
        _set(t, w, 1, 2, ITEM);
        _set(t, w, 1, 3, DEPOT);
        _set(t, w, 1, 4, ITEM);
        if (h == 7) _set(t, w, 1, 5, 0x10);
        _set(t, w, 1, h - 1, FIN);
        id = tm.addTrack(w, h, t);
    }

    function _carryMode() internal pure returns (WorldRegistry.ModeSpec memory m) {
        m.winCondition = 2;  // EVENT_COUNT
        m.winEventClass = 3; // EV_DELIVER
        m.carryEnabled = true;
        m.deliverReward = 40;
    }

    /// Register an EVENT_COUNT carry world with a given trial bar; returns worldId.
    function _carryWorld(uint32 bar) internal returns (uint32 world) {
        uint256 r = _corridor();
        uint256 tr = _corridorN(7);
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = r;
        world = wc.registerWorldMode(rungs, tr, true, bar, 100, 44, _carryMode());
    }

    // -- registerWorldMode: owner-only, validated, frozen --------------------
    function test_registerWorldMode_onlyOwner() public {
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = rung;
        vm.prank(address(0xBEEF));
        vm.expectRevert(WorldCampaign.NotOwner.selector);
        wc.registerWorldMode(rungs, trialTrack, true, 650, 100, 44, _carryMode());
    }

    /// registerWorldMode runs the SAME law-of-verbs gate as WorldRegistry: an
    /// EV_DELIVER world with carry disarmed is rejected (one shared source).
    function test_registerWorldMode_validation_revert() public {
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = rung;
        WorldRegistry.ModeSpec memory bad = _carryMode();
        bad.carryEnabled = false; // EV_DELIVER win without the mechanic
        vm.expectRevert(WorldRegistry.CarryRequired.selector);
        wc.registerWorldMode(rungs, trialTrack, true, 650, 100, 44, bad);
    }

    /// The creator mode reaches the engine through wc.train/wc.trial: a
    /// lightly-trained bud on the carry corridor actually DELIVERS (>0), and the
    /// carry readout is populated (proving carryEnabled propagated end-to-end).
    function test_carry_mode_reaches_engine_delivers() public {
        uint32 world = _carryWorld(1 /* trivial bar */);
        wc.budFromPet(world, 0, petId, 4242);
        _raise(world, 0, 32); // cheap: 32 races on a 3x6 track
        (uint32 mean, bool cert) = wc.trial(world, 0);
        // deliveries happened -> positive mean (finish-time worlds could not
        // produce this shape; a DNF would inflate, not this small positive count).
        assertGt(mean, 0, "carry world produced deliveries through wc flows");
        assertTrue(cert, "meanX10 >= bar(1) certifies");
        // the carry readout is non-empty ONLY when carryEnabled reached the engine.
        (uint16[] memory pk, uint16[] memory dv) = engine.getLastRaceCarry(address(this));
        assertEq(dv.length, 1, "carry mechanic armed at the engine (per-car delivers)");
        assertGt(pk[0], 0, "the bud picked items up");
    }

    /// EVENT_COUNT certification INVERTS the finish-time comparison: score >= bar
    /// certifies (more deliveries is better), where a racing world uses <=. The
    /// same trained bud certifies under a LOW bar and FAILS under a HIGH bar — the
    /// opposite of finish-time, where a low score would pass a high bar.
    function test_event_count_trial_inverts() public {
        // LOW bar: trained deliveries clear it -> certified.
        uint32 easy = _carryWorld(10);
        wc.budFromPet(easy, 0, petId, 4242);
        _raise(easy, 0, 32);
        (uint32 meanEasy, bool certEasy) = wc.trial(easy, 0);
        assertGt(meanEasy, 0);
        assertTrue(certEasy, "score >= low bar certifies (EVENT_COUNT direction)");

        // HIGH bar: the SAME modest delivery score is now BELOW the bar -> NOT
        // certified. Under the legacy racing rule (meanX10 <= bar) this same low
        // score WOULD pass — so a false here proves the inversion.
        uint32 hard = _carryWorld(10_000);
        wc.budFromPet(hard, 1, petId, 4242);
        _raise(hard, 1, 32);
        (uint32 meanHard, bool certHard) = wc.trial(hard, 1);
        assertLt(meanHard, 10_000, "modest delivery score is well below the high bar");
        assertFalse(certHard, "score < high bar does NOT certify (inverted vs racing)");
    }

    /// Regression: a plain racing world (registerWorld / zero ModeSpec) keeps the
    /// EXACT legacy finish-time trial — applyMode is a no-op, certification stays
    /// the <= direction. w1 was registered via registerWorld (no mode).
    function test_regression_racing_world_trial_unchanged() public {
        wc.budFromPet(w1, 0, petId, 4242);
        _raise(w1, 0, 240);
        (uint32 mean, bool cert) = wc.trial(w1, 0);
        // finish-time semantics: a fast mean is BELOW the bar and certifies.
        assertLe(mean, wc.TRIAL_BAR_X10(), "racing world still scores finish time");
        assertTrue(cert, "racing certification is the legacy <= direction");
    }
}
