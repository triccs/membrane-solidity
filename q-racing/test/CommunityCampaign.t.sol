// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {Bytes} from "../src/Bytes.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {IPetLens} from "../src/PetLens.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Workshop, IPocketGP} from "../src/Workshop.sol";
import {WorldRegistry} from "../src/WorldRegistry.sol";
import {CampaignLib} from "../src/CampaignLib.sol";
import {
    CommunityCampaign, IWorldRegistryRead, ICCPetNFT, ICampaignBuds, IInvertedGhostHook
} from "../src/CommunityCampaign.sol";
import {CommunityLoops} from "../src/CommunityLoops.sol";
import {ICommunityLoopsHook} from "../src/CommunityCampaign.sol";
import {InvertedGhost, IIGRegistry, IIGPublisher, IIGTracks, IIGPetNFT, IIGBuds} from "../src/InvertedGhost.sol";
import {TrackData} from "../script/TrackData.sol";
import {FamilyTracks} from "../src/FamilyTracks.sol";
import {IFamilyDraws} from "../src/WorldRegistry.sol";
import {CurriculumGate, ICurriculumArm} from "../src/CurriculumGate.sol";

/// Shared harness: REAL TrackManager / QRaceEngine / Workshop / WorldRegistry /
/// PetNFT / Bytes — no mocks stand in for any contract the flows touch
/// (MockCDT is the repo's own CDT stand-in, a plain ERC20). Workshop is
/// deployed with zero PocketGP/lens wiring because only publish()/publisherOf()
/// are exercised (Workshop.race is the only path that reads them).
abstract contract CommunityBase is Test {
    TrackManager tm;
    QRaceEngine engine;
    PetNFT petNFT;
    Bytes bytesTok; // q-racing BYTES (IG fee asset FEE_BYTES)
    MockCDT cdt;    // CDT (IG fee asset FEE_CDT)
    Workshop shop;
    WorldRegistry reg;
    CommunityCampaign cc;
    InvertedGhost ig;
    CommunityLoops loops;
    FamilyTracks fam; // the built-in track families (family rungs + probe pools)

    address alice = address(0xA11CE); // world / entry author
    address bob = address(0xB0B);     // player
    address carol = address(0xCA201); // IG poster
    address dave = address(0xDA7E);   // second entrant

    function setUp() public virtual {
        vm.warp(1_800_000_000);
        vm.roll(100);
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        petNFT = new PetNFT(address(this));
        bytesTok = new Bytes(address(this));
        cdt = new MockCDT();
        shop = new Workshop(tm, engine, IPocketGP(address(0)), bytesTok, IPetLens(address(0)));
        tm.setAuthor(address(shop), true);
        reg = new WorldRegistry(shop, IERC20(address(0)), address(0));
        fam = new FamilyTracks(tm); // production wiring (script/DeployStack.sol)
        tm.setAuthor(address(fam), true);
        reg.setFamilyTracks(IFamilyDraws(address(fam)));
        cc = new CommunityCampaign(
            engine,
            IWorldRegistryRead(address(reg)),
            ICCPetNFT(address(petNFT)),
            ICampaignBuds(address(0))
        );
        ig = new InvertedGhost(
            engine,
            IIGRegistry(address(reg)),
            IIGPublisher(address(shop)),
            IIGTracks(address(tm)),
            IIGPetNFT(address(petNFT)),
            IIGBuds(address(cc)),
            IIGBuds(address(0)),
            IERC20(address(cdt)),
            IERC20(address(bytesTok)),
            _brainEnabled()
        );
        cc.setInvertedGhost(IInvertedGhostHook(address(ig)));
        reg.setCurriculumArm(ICurriculumArm(address(cc))); // production wiring (DeployStack)
        loops = new CommunityLoops(
            engine, IWorldRegistryRead(address(reg)), ICampaignBuds(address(cc)), IERC20(address(cdt)), IERC20(address(bytesTok))
        );
        cc.setLoops(ICommunityLoopsHook(address(loops)));
        engine.setCaller(address(loops), true);
        engine.setCaller(address(cc), true);
        engine.setCaller(address(ig), true);
        engine.setCaller(address(this), true); // to give test pets a pre-trained brain

        address[4] memory ps = [alice, bob, carol, dave];
        for (uint256 i; i < 4; i++) {
            // IG fees are pulled by InvertedGhost only; CommunityCampaign itself
            // never touches a token (community budding is free)
            cdt.mint(ps[i], 1000e18);
            bytesTok.mint(ps[i], 1_000_000);
            vm.startPrank(ps[i]);
            cdt.approve(address(ig), type(uint256).max);
            bytesTok.approve(address(ig), type(uint256).max);
            cdt.approve(address(loops), type(uint256).max);
            bytesTok.approve(address(loops), type(uint256).max);
            vm.stopPrank();
        }
    }

    /// BRAIN-kind ghosts are ENABLED at deploy (owner ruling); the flag stays
    /// as a kill-switch (tested with a second instance).
    function _brainEnabled() internal pure virtual returns (bool) {
        return true;
    }

    // ------------------------------------------------------------- helpers
    /// QMGOO (clears every Workshop gate) with tile `flipIdx` repainted from paint
    /// (0x00) to road (0x10) — a distinct CONTENT variant. flipIdx 0 = verbatim.
    /// Paint cells: 20-23, 97, 110, 123, 136, 150-153.
    function _tiles(uint256 flipIdx) internal pure returns (uint8 w, uint8 h, bytes memory tiles) {
        (w, h, tiles) = TrackData.QMGOO();
        if (flipIdx != 0) {
            require(tiles[flipIdx] == 0x00, "flip must hit a paint tile");
            tiles[flipIdx] = 0x10;
        }
    }

    function _publish(address who, uint256 flipIdx) internal returns (uint256 trackId) {
        (uint8 w, uint8 h, bytes memory tiles) = _tiles(flipIdx);
        vm.prank(who);
        uint256 idx = shop.publish(w, h, tiles, bytes32("t"));
        (Workshop.Entry memory e,) = shop.get(idx);
        return e.trackId;
    }

    function _one(uint256 a) internal pure returns (uint256[] memory r) {
        r = new uint256[](1);
        r[0] = a;
    }

    /// A PetNFT pet for `who` with a pre-trained (tabular) brain on `track`.
    function _pet(address who, uint256 track, uint32 races) internal returns (uint256 petId) {
        petId = petNFT.mint(who);
        uint256[] memory ids = _one(petId);
        WorldRegistry.ModeSpec memory none;
        for (uint32 i; i < races; i++) {
            engine.runRace(address(this), ids, track, CampaignLib.trainCfg(i, 777, 0, none));
        }
    }

    function _brainHash(uint256 carId) internal view returns (bytes32) {
        (uint32[] memory hs, uint32[] memory q) = engine.getBrain(carId);
        (uint8 kind, uint256[] memory words) = engine.getNNBrain(carId);
        return keccak256(abi.encode(hs, q, kind, words));
    }

    /// Train rung 0 in 16-race blocks. On a GATED world (every IG entry since
    /// the 2026-10-04 ruling) this is the documented player protocol: probe
    /// after each block (the stop rule), and stop once the rung graduated
    /// (a graduated rung is locked).
    function _train(address who, uint32 world, uint8 slot, uint32 races) internal {
        (CurriculumGate memory g,,) = cc.curriculumOf(world);
        for (uint32 done; done < races; done += 16) {
            if (g.probeRaces != 0) {
                (uint64 grad,,,,,) = cc.rungState(who, world, slot);
                if (grad & 1 != 0) break;
            }
            vm.prank(who);
            cc.train(world, slot, 0, 16);
            if (g.probeRaces != 0) {
                vm.prank(who);
                cc.probe(world, slot, 0);
            }
        }
    }

    /// The probe gate every IG ENTRY must carry (mandatory since the owner
    /// ruling 2026-10-04, armed in the registration tx): a lenient SELF gate
    /// for tests that are about something else — one held-out race on the
    /// rung itself within 5.00x its optimal time (the IGBase calibration),
    /// no review, no rehearsal, no alpha drop.
    function _entryGate() internal pure virtual returns (CurriculumGate memory) {
        return CurriculumGate(1, 0, 0, 0, 50_000, 0);
    }

    /// An ungated curriculum (registerWorldFull's opt-out).
    function _noGate() internal pure returns (CurriculumGate memory g) {}

    /// registerEntryWorld with SELF probe sources on every rung + _entryGate().
    /// (A vm.prank before the call binds to the registry call: building the
    /// arguments makes no external call.)
    /// Open the trial for `who`'s bud: graduate every rung of `world` through
    /// the entry's MANDATORY probe gate (armed at registration, owner ruling
    /// 2026-10-04) — probe each rung, training 16 races on it after a failed
    /// probe. Returns the training races spent.
    function _graduate(address who, uint32 world, uint8 slot) internal returns (uint32 trained) {
        (, uint256[] memory rungs,,,,,,) = reg.worldSpec(world);
        for (uint256 r; r < rungs.length; r++) {
            bool gr;
            for (uint256 k; k < 12 && !gr; k++) {
                vm.prank(who);
                (, gr,,) = cc.probe(world, slot, r);
                if (!gr) {
                    vm.prank(who);
                    cc.train(world, slot, r, 16);
                    trained += 16;
                }
            }
            require(gr, "rung graduates");
        }
    }

    function _regEntry(uint32 openWorldId, uint256[] memory rungs, string memory name) internal returns (uint32) {
        return reg.registerEntryWorld(openWorldId, rungs, name, new uint16[](rungs.length), _entryGate());
    }
}

contract CommunityCampaignTest is CommunityBase {
    uint256 rung;
    uint256 trialT;
    uint32 world;

    function setUp() public override {
        super.setUp();
        rung = _publish(alice, 0);
        trialT = _publish(alice, 20); // distinct content, same family
        vm.prank(alice);
        // loose bar (mean steps*10 <= 400, DNF 100 over a 60-tick budget)
        world = reg.registerWorld(_one(rung), trialT, 400, 100, 60, "Alice World");
    }

    /// End to end: register via WorldRegistry -> bud from a PetNFT pet -> train
    /// -> free Trial -> certify; the parent pet brain is byte-identical before/after.
    function test_community_world_end_to_end() public {
        uint256 pet = _pet(bob, rung, 64);
        bytes32 before = _brainHash(pet);
        assertTrue(before != keccak256(abi.encode(new uint32[](0), new uint32[](0), uint8(0), new uint256[](0))));

        uint256 c0 = cdt.balanceOf(bob);
        uint256 b0 = bytesTok.balanceOf(bob);
        vm.prank(bob);
        cc.budFromPet(world, 0, pet, 4242);
        assertEq(cdt.balanceOf(bob), c0, "community budding is free (no CDT)");
        assertEq(bytesTok.balanceOf(bob), b0, "community budding is free (no BYTES)");
        (bool exists, bool cert, uint32 races,, uint256 carId) = cc.budInfo(bob, world, 0);
        assertTrue(exists);
        assertFalse(cert);
        assertEq(races, 0);
        assertEq(carId, cc.budCarId(bob, world, 0));
        (, bool fromPet,, uint256 parentCarId, uint32 gen) = cc.budDetail(bob, world, 0);
        assertTrue(fromPet);
        assertEq(parentCarId, pet);
        assertEq(gen, 1);

        _train(bob, world, 0, 96);
        vm.prank(bob);
        (uint32 meanX10, bool certified) = cc.trial(world, 0);
        emit log_named_uint("trial meanX10", meanX10);
        assertTrue(certified, "raised bud certifies on the loose bar");
        assertEq(cdt.balanceOf(bob) + bytesTok.balanceOf(bob), c0 + b0, "Trials are free");
        (, cert,,,) = cc.budInfo(bob, world, 0);
        assertTrue(cert);

        // plasticity law: certified buds never train again
        vm.prank(bob);
        vm.expectRevert(CommunityCampaign.BudIsCertified.selector);
        cc.train(world, 0, 0, 1);

        // growth node: the certified bud roots a bud in a second world
        uint256 rung2 = _publish(alice, 21);
        uint256 trial2 = _publish(alice, 22);
        vm.prank(alice);
        uint32 world2 = reg.registerWorld(_one(rung2), trial2, 400, 100, 60, "W2");
        vm.prank(bob);
        cc.budFromBud(world2, 3, world, 0, 9001);
        (, bool fp2,, uint256 parent2,) = cc.budDetail(bob, world2, 3);
        assertFalse(fp2);
        assertEq(parent2, cc.budCarId(bob, world, 0));

        // THE SAFETY INVARIANT: the pet entered only as a bud — its brain was
        // never written by budding, training, the trial, or branching.
        assertEq(_brainHash(pet), before, "parent pet brain unchanged");
    }

    /// Same invariant for an NN (kind 2) parent: weight words identical.
    function test_parent_nn_brain_unchanged() public {
        uint256 pet = petNFT.mint(bob);
        engine.setBrainKind(pet, 2, 99);
        (uint8 k0, uint256[] memory w0) = engine.getNNBrain(pet);
        assertEq(k0, 2);
        vm.prank(bob);
        cc.budFromPet(world, 1, pet, 5);
        assertEq(engine.brainKind(cc.budCarId(bob, world, 1)), 2, "bud inherits the kind");
        _train(bob, world, 1, 16);
        vm.prank(bob);
        cc.trial(world, 1);
        (uint8 k1, uint256[] memory w1) = engine.getNNBrain(pet);
        assertEq(k1, 2);
        assertEq(keccak256(abi.encode(w1)), keccak256(abi.encode(w0)), "parent NN weights unchanged");
    }

    /// The engine carId space is global: community buds live in their own
    /// keccak domain, disjoint from every other family.
    function test_disjoint_id_space() public {
        uint256 id = cc.budCarId(bob, world, 0);
        // same (player, world, slot) under the other domains
        assertTrue(id != uint256(keccak256(abi.encodePacked("WC.bud", bob, world, uint8(0)))), "vs WorldCampaign");
        assertTrue(id != uint256(keccak256(abi.encodePacked("GC.bud", uint256(world), bob))), "vs the retired GhostChallenge domain");
        assertTrue(id != uint256(keccak256(abi.encodePacked("WL.frozen", bob))), "vs WorldLoops");
        assertTrue(id != ig.ghostCarIdOf(world), "vs IG ghost");
        assertTrue(ig.ghostCarIdOf(world) != uint256(keccak256(abi.encodePacked("WC.bud", bob, world, uint8(0)))));
        // PetNFT ids are sequential small ints; GHOST_BASE family / rival ids are small constants
        assertGt(id, type(uint64).max, "far above sequential pet ids");
        assertTrue(id != 0x6057, "vs GHOST_BASE");
        // injective over player / world / slot
        assertTrue(id != cc.budCarId(alice, world, 0));
        assertTrue(id != cc.budCarId(bob, world + 1, 0));
        assertTrue(id != cc.budCarId(bob, world, 1));
        // and a real bud never aliases its parent pet id
        uint256 pet = petNFT.mint(bob);
        vm.prank(bob);
        cc.budFromPet(world, 0, pet, 1);
        assertTrue(cc.budCarId(bob, world, 0) != pet);
    }

    /// WorldCampaign parity: the shared constants match the measured values.
    function test_constants_match_worldcampaign() public view {
        assertEq(cc.SLOTS(), 9);
        assertEq(cc.TRIAL_RACES(), 8);
        assertEq(cc.TRAIN_CAP_PER_TX(), 16);
    }

    function test_guards_rebirth_delete() public {
        uint256 pet = petNFT.mint(bob);
        // ownership / slot bounds
        vm.prank(alice);
        vm.expectRevert(CommunityCampaign.NotYourPet.selector);
        cc.budFromPet(world, 0, pet, 1);
        vm.prank(bob);
        vm.expectRevert(CommunityCampaign.BadSlot.selector);
        cc.budFromPet(world, 9, pet, 1);
        // unknown world
        vm.prank(bob);
        vm.expectRevert(WorldRegistry.NoWorld.selector);
        cc.budFromPet(999, 0, pet, 1);
        // uncertified buds bear no children
        vm.prank(bob);
        cc.budFromPet(world, 0, pet, 1);
        vm.prank(bob);
        vm.expectRevert(CommunityCampaign.SourceNotCertified.selector);
        cc.budFromBud(world, 1, world, 0, 2);
        // WorldCampaign source not wired in this deployment
        vm.prank(bob);
        vm.expectRevert(CommunityCampaign.NoCampaign.selector);
        cc.budFromCampaignBud(world, 1, 1, 0, 2);
        // normal worlds have no ghost trial
        vm.prank(bob);
        vm.expectRevert(CommunityCampaign.NotGhostWorld.selector);
        cc.commitGhostTrial(world, 0);
        // train cap / bad rung
        vm.prank(bob);
        vm.expectRevert(CommunityCampaign.TooManyRaces.selector);
        cc.train(world, 0, 0, 17);
        vm.prank(bob);
        vm.expectRevert(CommunityCampaign.BadWorld.selector);
        cc.train(world, 0, 1, 1);

        // rebirth (free) resets the bud; a wallet with NO tokens at all can bud
        vm.prank(bob);
        cc.train(world, 0, 0, 8);
        vm.prank(bob);
        cc.budFromPet(world, 0, pet, 3);
        address pauper = address(0x9A0);
        uint256 pp = petNFT.mint(pauper);
        vm.prank(pauper);
        cc.budFromPet(world, 0, pp, 1);
        (,, uint32 races,,) = cc.budInfo(bob, world, 0);
        assertEq(races, 0);
        (,,,, uint32 gen) = cc.budDetail(bob, world, 0);
        assertEq(gen, 2);

        // delete frees the slot
        vm.prank(bob);
        cc.deleteBud(world, 0);
        vm.prank(bob);
        vm.expectRevert(CommunityCampaign.NoBud.selector);
        cc.train(world, 0, 0, 1);
    }

    /// Open (trial-only) worlds are not directly playable; entries inherit the
    /// trial and certify through the ghost trial only.
    function test_open_and_entry_world_routing() public {
        uint256 t = _publish(carol, 23);
        vm.prank(carol);
        uint32 open = reg.registerOpenWorld(t, 400, 100, 60, "Boss");
        (bool o, uint32 p) = reg.worldKind(open);
        assertTrue(o);
        assertEq(p, 0);
        uint256 pet = petNFT.mint(bob);
        vm.prank(bob);
        vm.expectRevert(CommunityCampaign.OpenWorld.selector);
        cc.budFromPet(open, 0, pet, 1);

        uint256 r = _publish(alice, 97);
        vm.prank(alice);
        uint32 entry = _regEntry(open, _one(r), "A's curriculum");
        (o, p) = reg.worldKind(entry);
        assertFalse(o);
        assertEq(p, open);
        (, uint256[] memory rungs, uint256 inheritedTrial, uint32 bar, uint16 dnf, uint16 mt,,) = reg.worldSpec(entry);
        assertEq(rungs.length, 1);
        assertEq(inheritedTrial, t, "entry inherits the trial");
        assertEq(bar, 400);
        assertEq(dnf, 100);
        assertEq(mt, 60);

        // no challenge posted: an entry is an ordinary (free) community world
        vm.prank(bob);
        cc.budFromPet(entry, 0, pet, 1);
        vm.prank(bob);
        vm.expectRevert(CommunityCampaign.GhostWorld.selector);
        cc.trial(entry, 0);
        // the entry's MANDATORY probe gate (armed at registration, 2026-10-04)
        // locks the ghost trial until every rung graduated — checked before
        // the ghost (no ghost is posted yet either)
        vm.prank(bob);
        vm.expectRevert(CommunityCampaign.TrialLocked.selector);
        cc.commitGhostTrial(entry, 0);
        // graduated (the documented protocol: 16 races, probe) -> no ghost yet
        _train(bob, entry, 0, 320);
        (uint64 grad,,,,,) = cc.rungState(bob, entry, 0);
        assertEq(grad, 1, "the entry's rung graduated");
        vm.prank(bob);
        vm.expectRevert(CommunityCampaign.NoGhost.selector);
        cc.commitGhostTrial(entry, 0);
    }
}
