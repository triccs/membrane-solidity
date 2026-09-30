// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// NN WORK / HOLD SENSE FIX + PER-CAR ITEMS — regression (2026-09-30,
// research/dailies-difficulty.md §5). Three claims:
//   1. DECODE INVARIANCE: every observation WITHOUT route flag 7 and without the
//      carry holding bit decodes to exactly the pre-fix columns (exhaustive over
//      all 7^4 flag hashes, both decoder entry points, a spread of ext words).
//   2. GENESIS INVARIANCE: the three Genesis founder lines' starters (the real
//      product brains, trained without items) drive W1 / W2 BYTE-IDENTICALLY —
//      a training block on every W1 + W2 rung and eval races on both Trials,
//      solo and head-to-head, chained into one replayHash digest pinned from a
//      run on the PRE-FIX engine (commit c6f71436).
//   3. The fix itself: flag 7 lights the direction's Normal + WORK column (never
//      the next direction's wall), the holding bit lights col 57, and a
//      2-car ACTOR-credit carry race gives each car its own copy of the items.

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {QBrainLib} from "../src/QBrainLib.sol";
import {WorldRegistry, ModeCfgLib} from "../src/WorldRegistry.sol";
import {CampaignLib} from "../src/CampaignLib.sol";
import {WorldBuilder} from "../script/WorldBuilder.sol";
import {TrackData} from "../script/TrackData.sol";
import {BrainLearner} from "../src/BrainLearner.sol";

contract SenseFixTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    address constant P = address(0xBEEF);

    /// keccak chain of every race's replayHash in test_genesis_w1_w2_invariant,
    /// recorded on the pre-fix engine (c6f71436). Re-derive with
    /// SENSEFIX_PRINT=1 on that commit if the W1/W2 content changes.
    bytes32 constant GENESIS_DIGEST = 0xe6287c1d7787720511739f85816a969a7c6da1d2fb30c29b368bce85e0758f6b;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
    }

    // ------------------------------------------------------------ 1. decode
    function _old(uint32 hash, uint32 ext) internal pure returns (uint256[] memory a) {
        a = new uint256[](22);
        uint256 n;
        for (uint256 d; d < 4; ++d) {
            uint256 flag = (hash >> (d * 4)) & 0xF;
            a[n++] = d * 7 + flag;
            if (ext == 0) continue;
            if (ext & QBrainLib.EXT_TIERA != 0 && flag != 0) a[n++] = 36 + d * 4 + ((ext >> (d * 2)) & 3);
            if (ext & (uint32(1) << (10 + d * 2)) != 0) a[n++] = 28 + d * 2;
            if (ext & (uint32(1) << (11 + d * 2)) != 0) a[n++] = 28 + d * 2 + 1;
            if (ext & QBrainLib.EXT_TIERC != 0 && flag == 5) a[n++] = 56 + d * 4 + ((ext >> (18 + d * 2)) & 3);
        }
        if (ext != 0 && ext & QBrainLib.EXT_TIERA != 0) a[n++] = 52 + ((ext >> 8) & 3);
        if (ext != 0 && ext & QBrainLib.EXT_DMTHREAT != 0) a[n++] = 56;
        assembly ("memory-safe") { mstore(a, n) }
    }

    function _eq(uint256[] memory a, uint256[] memory b) internal pure returns (bool) {
        if (a.length != b.length) return false;
        for (uint256 i; i < a.length; i++) if (a[i] != b[i]) return false;
        return true;
    }

    function test_decode_invariant_without_work_or_hold() public pure {
        uint32[6] memory exts = [
            uint32(0),
            QBrainLib.EXT_TIERA | 0x2D5,
            QBrainLib.EXT_TIERA | QBrainLib.EXT_TIERC | (0xE4 << 18) | 0x1B,
            (uint32(0xFF) << 10),
            QBrainLib.EXT_TIERA | QBrainLib.EXT_DMTHREAT | (uint32(0x15) << 10),
            QBrainLib.EXT_TIERC | (0x1B << 18)
        ];
        for (uint32 h; h < 2401; h++) {
            uint32 hash = (h % 7) | ((h / 7 % 7) << 4) | ((h / 49 % 7) << 8) | ((h / 343 % 7) << 12);
            require(_eq(QBrainLib.activeFromHash(hash), _old(hash, 0)), "activeFromHash drift");
            for (uint256 e; e < exts.length; e++) {
                require(_eq(QBrainLib.activeFrom(hash, exts[e]), _old(hash, exts[e])), "activeFrom drift");
            }
        }
    }

    // ------------------------------------------------------------ 3. the fix
    function test_work_and_hold_columns() public pure {
        // flag 7 UP, walls elsewhere: Normal-UP (4) + WORK-UP (59), never 7 (= DOWN's wall)
        uint256[] memory a = QBrainLib.activeFromHash(0x0007);
        assertEq(a.length, 5);
        assertEq(a[0], 4);
        assertEq(a[1], 59);
        assertEq(a[2], 7); // DOWN's own wall column (flag 0)
        // flag 7 RIGHT: Normal-RIGHT (25) + WORK-RIGHT (71); old decode hit col 28
        a = QBrainLib.activeFromHash(0x7000);
        assertEq(a[3], 25);
        assertEq(a[4], 71);
        // holding bit -> col 57, last
        a = QBrainLib.activeFromHash(0x14444 | 0x0700);
        assertEq(a.length, 6);
        assertEq(a[3], 67); // WORK-LEFT
        assertEq(a[5], 57);
        // Tier-C already emitted col 57 (opponent UP at speed bucket 1): no duplicate
        uint32 ext = QBrainLib.EXT_TIERC | (uint32(1) << 18);
        a = QBrainLib.activeFrom(0x10005, ext);
        uint256 c57;
        for (uint256 i; i < a.length; i++) if (a[i] == 57) c57++;
        assertEq(c57, 1);
    }

    function test_per_car_items() public {
        // a 1-wide corridor with ONE item then ONE deposit; two cars.
        (uint256 trk,) = _corridor();
        WorldRegistry.ModeSpec memory m;
        m.winCondition = 2;
        m.winEventClass = 3;
        m.carryEnabled = true;
        m.deliverReward = 40;
        engine.setBrainKind(11, 0, 1);
        engine.setBrainKind(12, 0, 2);
        uint256[] memory ids = new uint256[](2);
        ids[0] = 11;
        ids[1] = 12;
        uint8[] memory eps = new uint8[](2);
        uint256 both;
        for (uint32 s; s < 12; s++) {
            QRaceEngine.RaceCfg memory c;
            c.raceEps = eps;
            c.seed = 100 + s;
            c.maxTicks = 30;
            c.noContactTiles = 255; // D15 no-contact: both cars run the corridor
            c = ModeCfgLib.applyMode(c, m);
            engine.runRace(P, ids, trk, c);
            (uint16[] memory pk, uint16[] memory dv) = engine.getLastRaceCarry(P);
            // each car can pick the SAME single item (its own copy)
            if (pk[0] == 1 && pk[1] == 1) both++;
            assertLe(pk[0], 1);
            assertLe(pk[1], 1);
            assertLe(dv[0], pk[0]);
        }
        assertGt(both, 0, "both cars picked their own copy of the one item");
        // TEAM credit keeps ONE shared layer: never both
        m.deliverTeam = true;
        for (uint32 s; s < 12; s++) {
            QRaceEngine.RaceCfg memory c;
            c.raceEps = eps;
            c.seed = 100 + s;
            c.maxTicks = 30;
            c.noContactTiles = 255;
            c = ModeCfgLib.applyMode(c, m);
            engine.runRace(P, ids, trk, c);
            (uint16[] memory pk,) = engine.getLastRaceCarry(P);
            assertLe(uint256(pk[0]) + pk[1], 1, "team: one shared item");
        }
    }

    /// WORK DONE: a carry car with empty hands and an empty item layer stops
    /// (finished, no more moves) and, when every car is done, the EVENT_COUNT
    /// race ends before maxTicks. The tally is unchanged.
    function test_work_done_ends_the_carry_race() public {
        (uint256 trk,) = _corridor();
        WorldRegistry.ModeSpec memory m;
        m.winCondition = 2;
        m.winEventClass = 3;
        m.carryEnabled = true;
        m.deliverReward = 40;
        engine.setBrainKind(21, 0, 3);
        uint256[] memory ids = new uint256[](1);
        ids[0] = 21;
        uint256 done;
        for (uint32 s; s < 16; s++) {
            QRaceEngine.RaceCfg memory c;
            c.raceEps = new uint8[](1);
            c.raceEps[0] = 50; // a fresh brain: explore enough to deliver on some seeds
            c.seed = 300 + s;
            c.maxTicks = 60;
            c = ModeCfgLib.applyMode(c, m);
            engine.runRace(P, ids, trk, c);
            (, uint16[] memory dv) = engine.getLastRaceCarry(P);
            (,, uint16 ticks,,,,,, bytes memory fin) = engine.getLastRace(P);
            if (dv[0] == 1) {
                done++;
                assertEq(uint8(fin[0]), 1, "delivered its only item -> done");
                assertLt(ticks, 60, "every car done -> the event race ends early");
            } else {
                assertEq(uint8(fin[0]), 0, "never finishes on the (disarmed) finish anchor");
                assertEq(ticks, 60, "otherwise the event race runs to maxTicks");
            }
        }
        assertGt(done, 0);
    }

    /// Pickup hindsight credit: a delivered item pays half the deliver reward
    /// to the step whose action picked it up (hold bit 0 -> 1), nothing for an
    /// undelivered pickup, nothing under TEAM credit.
    function test_pickup_credit_and_p1_wall() public pure {
        QRaceEngine.Sim memory s;
        s.mode.deliverReward = 40;
        s.mode.winCondition = 2;
        QRaceEngine.Car memory car;
        car.histHash = new uint32[](8);
        car.histDeliver = new uint8[](8);
        // steps: 0,1 empty; pick at action 1 (step 2 holds); deliver at step 4;
        // pick again at action 5 (step 6 holds), never delivered
        uint32 H = QBrainLib.HOLD_BIT;
        car.histHash[2] = H;
        car.histHash[3] = H;
        car.histHash[4] = H;
        car.histHash[6] = H;
        car.histHash[7] = H;
        car.histDeliver[4] = 1;
        int256[] memory c = BrainLearner.pickupCredit(s, car, 8);
        assertEq(c[1], 20, "the pickup action of the delivered item");
        int256 total;
        for (uint256 i; i < 8; i++) total += c[i];
        assertEq(total, 20, "the undelivered pickup pays nothing");
        s.mode.deliverPayee = 1; // PAYEE_TEAM
        assertEq(BrainLearner.pickupCredit(s, car, 8).length, 0, "TEAM credit: no pickup credit");
        // P1 final-wall stamp: dropped only in EVENT_COUNT races
        car.hitWall = true;
        assertFalse(BrainLearner.p1Wall(s, car));
        s.mode.winCondition = 0;
        assertTrue(BrainLearner.p1Wall(s, car));
    }

    function _corridor() internal returns (uint256 id, uint256 cells) {
        // row 0 wall; col 1: S S . I . . D . F (two starts stacked)
        uint8 w = 3;
        uint8 h = 11;
        bytes memory t = new bytes(uint256(w) * h);
        for (uint256 i; i < t.length; i++) t[i] = bytes1(uint8(0x11));
        uint8[9] memory col = [uint8(0x18), 0x18, 0x10, 0x90, 0x10, 0x10, 0xA0, 0x10, 0x14];
        for (uint256 y; y < 9; y++) t[(y + 1) * w + 1] = bytes1(col[y]);
        id = tm.addTrack(w, h, t);
        cells = t.length;
    }

    // --------------------------------------------------- 2. Genesis on W1/W2
    function test_genesis_w1_w2_invariant() public {
        QRaceEngine e = engine;
        W12 memory r = _buildW12();
        string memory json = vm.readFile("script/data/genesis-stars.json");
        string[3] memory lines = ["ladder", "ring", "balanced"];
        WorldRegistry.ModeSpec memory m0;
        bytes32 dig;
        uint256[] memory w1 = new uint256[](6);
        w1[0] = r.rookie;
        w1[1] = r.t1j;
        w1[2] = r.t3j;
        w1[3] = r.pool0;
        w1[4] = r.venturiA;
        w1[5] = r.venturiE;
        for (uint256 l; l < 3; l++) {
            string memory root = string.concat(".", lines[l]);
            uint8 kind = uint8(vm.parseJsonUint(json, string.concat(root, ".kind")));
            string[] memory raw = vm.parseJsonStringArray(json, string.concat(root, ".words"));
            uint256[] memory words = new uint256[](raw.length);
            for (uint256 i; i < raw.length; i++) words[i] = vm.parseUint(raw[i]);
            uint256 founder = 0x57A00001 + l;
            e.setBrainKind(founder, kind, 1);
            e.setNNBrainWeights(founder, words);
            uint256 bud = 0xB0D0 + l;
            CampaignLib.bud(e, founder, bud, uint32(77 + l));
            uint256[] memory one = new uint256[](1);
            one[0] = bud;
            // training block across the W1 + W2 rungs (the product train cfg)
            for (uint32 i; i < 24; i++) {
                e.runRace(P, one, w1[i % 6], CampaignLib.trainCfg(i, uint32(900 + l), kind, m0));
                dig = _chain(dig);
            }
            // eval: both Trials solo, then head-to-head vs the founder (daily cfg shape)
            for (uint32 s; s < 6; s++) {
                e.runRace(P, one, s % 2 == 0 ? r.trial1 : r.trial2, CampaignLib.trialCfg(0, kind, 500 + s, m0));
                dig = _chain(dig);
                uint256[] memory two = new uint256[](2);
                two[0] = bud;
                two[1] = founder;
                QRaceEngine.RaceCfg memory c;
                c.raceEps = new uint8[](2);
                c.raceEps[0] = 4;
                c.raceEps[1] = 3;
                c.duelGame = 1;
                c.noLearnMask = 3;
                c.nnExtInputs = true;
                c.seed = 700 + s;
                e.runRace(P, two, s % 2 == 0 ? r.trial1 : r.venturiB, c);
                dig = _chain(dig);
            }
            (, uint256[] memory after_) = e.getNNBrain(bud);
            dig = keccak256(abi.encode(dig, after_));
        }
        if (vm.envOr("SENSEFIX_PRINT", uint256(0)) != 0) emit log_bytes32(dig);
        else assertEq(dig, GENESIS_DIGEST, "Genesis starters' W1/W2 driving changed");
    }

    function _chain(bytes32 dig) internal view returns (bytes32) {
        (,,,,, bytes32 rh,,,) = engine.getLastRace(P);
        return keccak256(abi.encode(dig, rh));
    }

    /// W1 + W2 content only (WorldBuilder's painters; no world registration).
    /// the pre-2026-09-30 W1 + W2 tracks the Genesis digest was pinned on
    struct W12 {
        uint256 rookie;
        uint256 t1j;
        uint256 t3j;
        uint256 pool0;
        uint256 venturiA;
        uint256 venturiB;
        uint256 venturiE;
        uint256 trial1;
        uint256 trial2;
    }

    function _buildW12() internal returns (W12 memory r) {
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        r.rookie = tm.addTrack(w, h, tiles);
        r.t1j = WorldBuilder._buildLadder(tm, 1, 0xA1);
        r.t3j = WorldBuilder._buildLadder(tm, 3, 0xB2);
        r.pool0 = WorldBuilder._buildLadder(tm, 6, 0x60);
        r.venturiA = WorldBuilder._buildVenturi(tm, 0x0A);
        r.venturiB = WorldBuilder._buildVenturi(tm, 0x0B);
        r.venturiE = WorldBuilder._buildVenturi(tm, 0x0E);
        r.trial1 = WorldBuilder.buildLeadLadder(tm, 7, 0x21, 4);
        r.trial2 = WorldBuilder._buildVenturi(tm, 0x0C);
    }
}
