// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {BrainStore, ILearner, IBrainKindOps} from "../src/BrainStore.sol";
import {TrackData} from "../script/TrackData.sol";
import {imgReceive, imgSim} from "../src/QRaceBase.sol";

/// A v2 LEARNER (BrainStore.setLearner): instead of TD it stamps a counter into
/// the extension store of every WRITABLE car — visible proof of which learner
/// ran and which cars it touched.
contract StampLearner is ILearner {
    function learn(uint256 brainsSlot, uint256 simPtr, uint256 len) external {
        imgReceive(len);
        QRaceEngine.Sim memory s = imgSim(simPtr);
        BrainStore.Brains storage b;
        assembly ("memory-safe") { b.slot := brainsSlot }
        for (uint256 i; i < s.cars.length; i++) {
            if (s.writable[i]) b.ext[s.cars[i].id][0] += 1;
        }
    }
}

/// A codec for a registered 12-wide MLP kind (86 int16-lane words): init =
/// deterministic words from the seed; breed = copy (mutatePct 0 exact).
contract Mlp12Ops is IBrainKindOps {
    uint256 constant WORDS = 86; // ceil((72*16 + 16 + 16*12 + 12) / 16)

    function _b(uint256 slot) internal pure returns (BrainStore.Brains storage b) {
        assembly ("memory-safe") { b.slot := slot }
    }

    function init(uint256 brainsSlot, uint256 carId, uint8 kind, uint32 seed) external {
        uint256[] storage w = _b(brainsSlot).nnW[carId];
        while (w.length > WORDS) w.pop();
        while (w.length < WORDS) w.push(0);
        for (uint256 i; i < WORDS; i++) w[i] = uint256(keccak256(abi.encode(seed, kind, i)));
    }

    function breed(uint256 brainsSlot, uint256 a, uint256, uint256 child, uint8, uint32 seed, uint8 mutatePct) external {
        BrainStore.Brains storage b = _b(brainsSlot);
        uint256[] storage src = b.nnW[a];
        uint256[] storage dst = b.nnW[child];
        while (dst.length > src.length) dst.pop();
        while (dst.length < src.length) dst.push(0);
        for (uint256 i; i < src.length; i++) dst[i] = src[i];
        if (mutatePct != 0) dst[0] ^= seed;
    }
}

/// BrainStore future-proofing (research/rules-modules.md §4a): a rules version
/// >= 2 can bring its own LEARNER and a registered brain kind its own CODEC,
/// both owner-registered and set-once, without redeploying the permanent store.
contract BrainStorePlugTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    BrainStore store;
    uint256 rookie;
    address constant PLAYER = address(0xCAFE);

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        store = engine.brainStore();
        engine.setGame(address(this));
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        rookie = tm.addTrack(w, h, tiles);
    }

    function _one(uint256 a) internal pure returns (uint256[] memory r) {
        r = new uint256[](1);
        r[0] = a;
    }

    function _train(uint32 seed) internal pure returns (QRaceEngine.RaceCfg memory c) {
        c.training = true;
        c.epsPct = 60;
        c.decay = true;
        c.raceEps = new uint8[](0);
        c.seed = seed;
        c.alphaPpm = 100_000;
    }

    function _tab(uint256 id) internal view returns (bytes32) {
        (uint32[] memory hs, uint32[] memory qs) = engine.getBrain(id);
        return keccak256(abi.encode(hs, qs));
    }

    function test_learner_registration_guards() public {
        uint16 v2 = engine.registerRules(engine.rulesModule(1));
        address l = address(new StampLearner());
        vm.prank(address(0xBAD));
        vm.expectRevert(BrainStore.NotOwner.selector);
        store.setLearner(v2, l);
        vm.expectRevert(abi.encodeWithSelector(BrainStore.LearnerSet.selector, uint16(1)));
        store.setLearner(1, l); // v1's learner is the linked BrainLearner, forever
        vm.expectRevert(abi.encodeWithSelector(BrainStore.NoCode.selector, address(0x1234)));
        store.setLearner(v2, address(0x1234));
        store.setLearner(v2, l);
        assertEq(store.learnerOf(v2), l);
        address l2 = address(new StampLearner());
        vm.expectRevert(abi.encodeWithSelector(BrainStore.LearnerSet.selector, v2));
        store.setLearner(v2, l2);
    }

    /// The registered learner runs for (and only for) its version's races and
    /// only touches cars bound to it; v1 and a version without a learner keep
    /// the linked BrainLearner (TD) byte-exact.
    function test_registered_learner_trains_its_version_only() public {
        uint16 v2 = engine.registerRules(engine.rulesModule(1));
        uint16 v3 = engine.registerRules(engine.rulesModule(1));
        store.setLearner(v2, address(new StampLearner()));

        uint256 pet = 7; // v1
        uint256 bud2 = uint256(keccak256("plug.bud2"));
        uint256 bud3 = uint256(keccak256("plug.bud3"));
        engine.bindRules(bud2, v2);
        engine.bindRules(bud3, v3);

        engine.runRace(PLAYER, _one(pet), rookie, _train(1));
        (uint32 seen,,) = engine.brainStats(pet);
        assertGt(seen, 0, "v1 races keep the linked TD learner");
        assertEq(store.extWord(pet, 0), 0);

        engine.runRaceRules(PLAYER, _one(bud2), rookie, _train(2), v2);
        assertEq(store.extWord(bud2, 0), 1, "v2's registered learner ran");
        (seen,,) = engine.brainStats(bud2);
        assertEq(seen, 0, "and replaced the TD pass for v2");

        // mixed field under v2: the learner sees the v1 pet as NOT writable
        bytes32 petBefore = _tab(pet);
        uint256[] memory ids = new uint256[](2);
        ids[0] = bud2;
        ids[1] = pet;
        engine.runRaceRules(PLAYER, ids, rookie, _train(3), v2);
        assertEq(store.extWord(bud2, 0), 2);
        assertEq(store.extWord(pet, 0), 0, "a v2 learner never touches a v1 brain");
        assertEq(_tab(pet), petBefore);

        // a version without a registered learner falls back to BrainLearner
        engine.runRaceRules(PLAYER, _one(bud3), rookie, _train(4), v3);
        (seen,,) = engine.brainStats(bud3);
        assertGt(seen, 0, "no learner registered -> the linked TD learner");
        assertEq(store.extWord(bud3, 0), 0);
    }

    /// A NEW brain kind (a 12-wide head, kind 5) becomes a first-class brain
    /// once its codec is registered: set / reset / bud (setBrainKind +
    /// breedBrains, i.e. CampaignLib.bud) / exact clone / weight import all work.
    function test_kind_ops_make_a_new_kind_first_class() public {
        store.registerKind(5, 12);
        uint256 a = 100;
        vm.expectRevert(bytes("kind"));
        engine.setBrainKind(a, 5, 1); // no codec yet
        address ops = address(new Mlp12Ops());
        vm.prank(address(0xBAD));
        vm.expectRevert(BrainStore.NotOwner.selector);
        store.setKindOps(5, ops);
        vm.expectRevert(abi.encodeWithSelector(BrainStore.KindOpsSet.selector, uint8(6)));
        store.setKindOps(6, ops); // unregistered kind
        store.setKindOps(5, ops);
        vm.expectRevert(abi.encodeWithSelector(BrainStore.KindOpsSet.selector, uint8(5)));
        store.setKindOps(5, ops);

        engine.setBrainKind(a, 5, 42);
        (uint8 k, uint256[] memory wa) = engine.getNNBrain(a);
        assertEq(k, 5);
        assertEq(wa.length, 86);
        assertEq(wa[3], uint256(keccak256(abi.encode(uint32(42), uint8(5), uint256(3)))));

        // bud = setBrainKind(child, kind) + breedBrains (the CampaignLib.bud path)
        uint256 child = 101;
        engine.setBrainKind(child, 5, 9);
        engine.breedBrains(a, a, child, 9, 0, 100);
        (, uint256[] memory wc) = engine.getNNBrain(child);
        assertEq(keccak256(abi.encode(wc)), keccak256(abi.encode(wa)), "mutatePct 0 = exact clone");
        engine.breedBrains(a, a, child, 9, 15, 100);
        (, wc) = engine.getNNBrain(child);
        assertTrue(wc[0] != wa[0], "mutation goes through the codec");

        // reset = deterministic re-init from the stored seed
        uint256[] memory imported = new uint256[](86);
        imported[0] = 1;
        engine.setNNBrainWeights(a, imported);
        (, uint256[] memory wi) = engine.getNNBrain(a);
        assertEq(wi[0], 1);
        vm.expectRevert(bytes("len"));
        engine.setNNBrainWeights(a, new uint256[](84));
        engine.resetBrain(a);
        (, uint256[] memory wr) = engine.getNNBrain(a);
        assertEq(keccak256(abi.encode(wr)), keccak256(abi.encode(wa)), "reset re-inits from the seed");
    }
}
