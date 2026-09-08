// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {GhostChallenge, IWorldCampaignView, ITrackCount} from "../src/GhostChallenge.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TrackData} from "../script/TrackData.sol";

contract GhostChallengeTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    PetNFT petNFT;
    WorldCampaign wc;
    GhostChallenge gc;
    MockCDT cdt;
    address constant REV = address(0xD15);

    uint256 rung;       // ROOKIE — the curriculum track players train on
    uint256 ghostTrack; // ROOKIE re-added under a fresh id: never trained BY ID
    uint32 w1;          // rootable WorldCampaign world (for the certified-source path)
    uint256 petId;
    uint64 deadline;

    // measured: a raised tabular bud clears bar 650 on the easy (ROOKIE) ghost.
    uint32 constant BAR = 650;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        petNFT = new PetNFT(address(this));
        cdt = new MockCDT();
        wc = new WorldCampaign(engine, IPetNFTView(address(petNFT)), IERC20(address(cdt)), REV);
        gc = new GhostChallenge(
            engine,
            IPetNFTView(address(petNFT)),
            IWorldCampaignView(address(wc)),
            ITrackCount(address(tm)),
            IERC20(address(cdt)),
            REV
        );
        engine.setCaller(address(wc), true);
        engine.setCaller(address(gc), true);

        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        rung = tm.addTrack(w, h, tiles);
        ghostTrack = tm.addTrack(w, h, tiles); // same layout, distinct id

        uint256[] memory rungs = new uint256[](1);
        rungs[0] = rung;
        w1 = wc.registerWorld(rungs, ghostTrack, true);

        petId = petNFT.mint(address(this));
        cdt.mint(address(this), 1000e18);
        cdt.approve(address(wc), type(uint256).max);
        cdt.approve(address(gc), type(uint256).max);

        deadline = uint64(block.timestamp + 30 days);
    }

    // curriculum = [rung]; ghost track is a distinct id, never in the curriculum
    function _curriculum() internal view returns (uint256[] memory ct) {
        ct = new uint256[](1);
        ct[0] = rung;
    }

    function _post() internal returns (uint256 id) {
        id = gc.postChallenge(ghostTrack, BAR, 100, 0, deadline);
    }

    function _train(uint256 challengeId, uint32 races) internal {
        for (uint32 done; done < races; done += 16) {
            gc.trainEntry(challengeId, 0, 16);
        }
    }

    // ---------------------------------------------------------------- happy path
    function test_post_enter_train_attempt() public {
        uint256 id = _post();
        (bool exists, uint256 gTrack, uint32 bar,,, uint64 dl) = gc.challengeInfo(id);
        assertTrue(exists);
        assertEq(gTrack, ghostTrack);
        assertEq(bar, BAR);
        assertEq(dl, deadline);

        uint256 carId = gc.enterChallenge(id, _curriculum(), false, petId, 0, 0, 4242);
        assertEq(carId, gc.entryCarId(id, address(this)));
        (bool eExists,, uint32 races,,,,) = gc.entryInfo(id, address(this));
        assertTrue(eExists);
        assertEq(races, 0);

        _train(id, 288);
        (,, uint32 racesAfter,,,,) = gc.entryInfo(id, address(this));
        assertEq(racesAfter, 288);

        (uint32 mean, bool felled) = gc.attemptGhost(id);
        assertTrue(felled, "raised tabular bud fells the easy ghost");
        assertLe(mean, BAR);

        (, bool eFelled,,, uint32 fellRaces,,) = gc.entryInfo(id, address(this));
        assertTrue(eFelled);
        assertEq(fellRaces, 288, "score = total training races at felling");

        // a felled lineage is done: no re-train, no re-attempt
        vm.expectRevert(GhostChallenge.AlreadyFelled.selector);
        gc.trainEntry(id, 0, 1);
        vm.expectRevert(GhostChallenge.AlreadyFelled.selector);
        gc.attemptGhost(id);
    }

    // --------------------------------------------------------- ghost-in-curriculum
    function test_ghost_in_curriculum_reverts() public {
        uint256 id = _post();
        uint256[] memory bad = new uint256[](2);
        bad[0] = rung;
        bad[1] = ghostTrack; // the trial-is-not-a-rung rule
        vm.expectRevert(GhostChallenge.GhostInCurriculum.selector);
        gc.enterChallenge(id, bad, false, petId, 0, 0, 1);
    }

    function test_bad_curriculum_bounds() public {
        uint256 id = _post();
        uint256[] memory empty = new uint256[](0);
        vm.expectRevert(GhostChallenge.BadCurriculum.selector);
        gc.enterChallenge(id, empty, false, petId, 0, 0, 1);

        uint256[] memory tooMany = new uint256[](13);
        for (uint256 i; i < 13; i++) tooMany[i] = rung;
        vm.expectRevert(GhostChallenge.BadCurriculum.selector);
        gc.enterChallenge(id, tooMany, false, petId, 0, 0, 1);
    }

    // ------------------------------------------------------------------- deadlines
    function test_deadline_reverts() public {
        // posting a past deadline is rejected
        vm.expectRevert(GhostChallenge.DeadlineInPast.selector);
        gc.postChallenge(ghostTrack, BAR, 100, 0, uint64(block.timestamp));

        uint256 id = _post();
        gc.enterChallenge(id, _curriculum(), false, petId, 0, 0, 4242);
        _train(id, 16);

        // warp past the deadline: no more training or attempts
        vm.warp(deadline + 1);
        vm.expectRevert(GhostChallenge.DeadlinePassed.selector);
        gc.trainEntry(id, 0, 1);
        vm.expectRevert(GhostChallenge.DeadlinePassed.selector);
        gc.attemptGhost(id);
        // and no late entries
        address late = address(0x1A7E);
        uint256 latePet = petNFT.mint(late);
        cdt.mint(late, 10e18);
        vm.startPrank(late);
        cdt.approve(address(gc), type(uint256).max);
        vm.expectRevert(GhostChallenge.DeadlinePassed.selector);
        gc.enterChallenge(id, _curriculum(), false, latePet, 0, 0, 1);
        vm.stopPrank();
    }

    function test_ghost_track_must_exist() public {
        uint256 nonexistent = tm.trackCount(); // one past the dense range
        vm.expectRevert(GhostChallenge.GhostTrackMissing.selector);
        gc.postChallenge(nonexistent, BAR, 100, 0, deadline);
    }

    // ---------------------------------------------------- score recording & views
    function test_two_players_score_recording() public {
        uint256 id = _post();

        // Player A (this): trains MORE but fells FIRST.
        gc.enterChallenge(id, _curriculum(), false, petId, 0, 0, 4242);
        _train(id, 288);

        // Player B (alice): trains FEWER, fells LATER.
        address alice = address(0xA11CE);
        uint256 alicePet = petNFT.mint(alice);
        cdt.mint(alice, 100e18);
        vm.startPrank(alice);
        cdt.approve(address(gc), type(uint256).max);
        uint256[] memory ct = new uint256[](1);
        ct[0] = rung;
        gc.enterChallenge(id, ct, false, alicePet, 0, 0, 777);
        for (uint32 done; done < 256; done += 16) {
            gc.trainEntry(id, 0, 16);
        }
        vm.stopPrank();

        // A fells first
        (uint32 meanA, bool felledA) = gc.attemptGhost(id);
        assertTrue(felledA, "A fells");
        assertLe(meanA, BAR);

        // time passes, then B fells
        vm.warp(block.timestamp + 3600);
        vm.prank(alice);
        (uint32 meanB, bool felledB) = gc.attemptGhost(id);
        assertTrue(felledB, "B fells");
        assertLe(meanB, BAR);

        assertEq(gc.finisherCount(id), 2);

        // first-to-fell = A (earlier timestamp)
        (address firstP, uint32 firstRaces,) = gc.firstToFell(id);
        assertEq(firstP, address(this), "A felled first");
        assertEq(firstRaces, 288);

        // fewest-races = B (256 < 288), even though B felled later
        (address fewP, uint32 fewRaces,) = gc.fewestRaces(id);
        assertEq(fewP, alice, "alice trained the fewest races");
        assertEq(fewRaces, 256);
    }

    // ------------------------------------------------------- certified-source path
    function test_enter_from_certified_bud() public {
        // Raise a WorldCampaign bud to certification, then use it as the parent.
        wc.budFromPet(w1, 0, petId, 4242);
        for (uint32 done; done < 240; done += 16) {
            wc.train(w1, 0, 0, 16);
        }
        (uint32 wcMean,) = wc.trial(w1, 0);
        assertLe(wcMean, wc.TRIAL_BAR_X10());
        (, bool certified,,,) = wc.budInfo(address(this), w1, 0);
        assertTrue(certified, "WC bud certified");

        uint256 id = _post();
        // uncertified source is rejected (slot 1 is empty)
        vm.expectRevert(GhostChallenge.NoBud.selector);
        gc.enterChallenge(id, _curriculum(), true, 0, w1, 1, 1);

        // certified source accepted; child bred from the certified bud's brain
        uint256 carId = gc.enterChallenge(id, _curriculum(), true, 0, w1, 0, 9001);
        assertEq(carId, gc.entryCarId(id, address(this)));
        (bool eExists,,,,,,) = gc.entryInfo(id, address(this));
        assertTrue(eExists);
    }

    function test_source_not_certified_reverts() public {
        // an existing-but-uncertified WC bud cannot parent an entry
        wc.budFromPet(w1, 0, petId, 4242);
        uint256 id = _post();
        vm.expectRevert(GhostChallenge.SourceNotCertified.selector);
        gc.enterChallenge(id, _curriculum(), true, 0, w1, 0, 1);
    }

    // ------------------------------------------------------------- fee & one-entry
    function test_enter_collects_cdt() public {
        uint256 id = _post();
        assertEq(cdt.balanceOf(REV), 0);
        gc.enterChallenge(id, _curriculum(), false, petId, 0, 0, 4242);
        assertEq(cdt.balanceOf(REV), gc.BUD_CDT_FEE(), "entry = one budding = 1 CDT");
    }

    function test_one_entry_per_player() public {
        uint256 id = _post();
        gc.enterChallenge(id, _curriculum(), false, petId, 0, 0, 4242);
        vm.expectRevert(GhostChallenge.AlreadyEntered.selector);
        gc.enterChallenge(id, _curriculum(), false, petId, 0, 0, 4243);
    }

    function test_enter_no_approval_reverts() public {
        uint256 id = _post();
        address bob = address(0xB0B);
        uint256 bobPet = petNFT.mint(bob);
        cdt.mint(bob, 100e18); // has CDT, never approves gc
        vm.prank(bob);
        vm.expectRevert();
        gc.enterChallenge(id, _curriculum(), false, bobPet, 0, 0, 1);
    }

    function test_not_your_pet_reverts() public {
        uint256 id = _post();
        address bob = address(0xB0B);
        vm.prank(bob);
        vm.expectRevert(GhostChallenge.NotYourPet.selector);
        gc.enterChallenge(id, _curriculum(), false, petId, 0, 0, 1);
    }
}
