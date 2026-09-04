// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {TrackData} from "../script/TrackData.sol";

contract WorldCampaignTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    PetNFT petNFT;
    WorldCampaign wc;
    uint256 rung; // rookie track, the world's single curriculum rung
    uint256 trialTrack; // same layout re-added under a new id: never-trained BY ID,
        // easy enough that a raised tabular bud certifies (the pass path)
    uint32 w1; // rootable entry world
    uint32 w2; // non-rootable (buds must come from certified buds)
    uint256 petId;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        petNFT = new PetNFT(address(this));
        wc = new WorldCampaign(engine, IPetNFTView(address(petNFT)));
        engine.setCaller(address(wc), true);
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        rung = tm.addTrack(w, h, tiles);
        trialTrack = tm.addTrack(w, h, tiles);
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = rung;
        w1 = wc.registerWorld(rungs, trialTrack, true);
        w2 = wc.registerWorld(rungs, trialTrack, false);
        petId = petNFT.mint(address(this));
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
        // trial track must not be a rung
        uint256[] memory badRungs = new uint256[](1);
        badRungs[0] = trialTrack;
        vm.expectRevert(WorldCampaign.BadWorld.selector);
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
}
