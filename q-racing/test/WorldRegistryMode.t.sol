// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PocketGP} from "../src/PocketGP.sol";
import {Bytes} from "../src/Bytes.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {PetLens, IPetLens} from "../src/PetLens.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {Standings} from "../src/Standings.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Workshop, IPocketGP} from "../src/Workshop.sol";
import {WorldRegistry, ModeCfgLib} from "../src/WorldRegistry.sol";
import {TileTable} from "../src/TileTable.sol";
import {TrackData} from "../script/TrackData.sol";

/// L2 step 4 — creator ModeSpec registration + validation + inert-degrade.
contract WorldRegistryModeTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    PocketGP game;
    Bytes token;
    MockCDT cdt;
    Workshop shop;
    WorldRegistry reg;

    address alice = address(0xA11CE);
    address constant REV = address(0xD15);

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        cdt = new MockCDT();
        game = new PocketGP(engine, tm, IERC20(address(cdt)));
        engine.setGame(address(game));
        tm.setGame(address(game));
        token = new Bytes(address(game));
        game.setToken(token);
        PetNFT petNFT = new PetNFT(address(game));
        game.setPetNFT(petNFT);
        PetLens lens = new PetLens(game, petNFT);
        Standings standings = new Standings();
        standings.setWriter(address(game), true);
        game.setStandings(standings);
        shop = new Workshop(tm, engine, IPocketGP(address(game)), token, IPetLens(address(lens)));
        tm.setAuthor(address(shop), true);
        engine.setCaller(address(shop), true);
        reg = new WorldRegistry(shop, IERC20(address(cdt)), REV);
        vm.warp(1_800_000_000);
        // NB: no CDT minting / approval — registration is fee-free (step 4).
    }

    // -- helpers -------------------------------------------------------------
    function _publishAs(address who) internal returns (uint256 trackId) {
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.QMGOO();
        vm.prank(who);
        uint256 idx = shop.publish(w, h, tiles, bytes32("t"));
        (Workshop.Entry memory e,) = shop.get(idx);
        return e.trackId;
    }

    /// Publish two rungs + a trial owned by `who`, returning (rungs, trial).
    function _bundle(address who) internal returns (uint256[] memory rungs, uint256 trial) {
        uint256 r0 = _publishAs(who);
        trial = _publishAs(who);
        rungs = new uint256[](1);
        rungs[0] = r0;
    }

    function _emptyMode() internal pure returns (WorldRegistry.ModeSpec memory m) {}

    // -- default-absent == legacy racing -------------------------------------
    function test_plain_world_has_no_mode() public {
        (uint256[] memory rungs, uint256 trial) = _bundle(alice);
        vm.prank(alice);
        uint32 id = reg.registerWorld(rungs, trial, 650, 100, 0, "Plain");
        (bool hasMode, WorldRegistry.ModeSpec memory m) = reg.worldModeSpec(id);
        assertFalse(hasMode, "plain world carries no ModeSpec");
        assertEq(m.winCondition, 0, "absent mode reads FINISH_ORDER (row zero)");
        assertEq(m.carHp, 0);
        assertEq(m.smashReward, 0);
        assertEq(m.harvestReward, 0);
        assertEq(m.tileClasses.length, 0);
    }

    // -- happy path: ELIMINATION deathmatch world ----------------------------
    function test_register_elimination_world() public {
        (uint256[] memory rungs, uint256 trial) = _bundle(alice);
        WorldRegistry.ModeSpec memory m = _emptyMode();
        m.winCondition = 1; // ELIMINATION
        m.carHp = 64;
        m.hitReward = 8;
        m.hitPenalty = 2;
        m.tileClasses = abi.encodePacked(bytes1(0xF0)); // CRATE (cover)

        vm.prank(alice);
        uint32 id = reg.registerModeWorld(rungs, trial, 650, 100, 200, "Deathmatch", m);

        (bool hasMode, WorldRegistry.ModeSpec memory got) = reg.worldModeSpec(id);
        assertTrue(hasMode);
        assertEq(got.winCondition, 1);
        assertEq(got.carHp, 64);
        assertEq(got.hitReward, 8);
        assertEq(got.hitPenalty, 2);
        assertEq(got.tileClasses.length, 1);
        assertEq(uint8(got.tileClasses[0]), 0xF0);
    }

    // -- happy path: EVENT_COUNT harvest world -------------------------------
    function test_register_event_count_world() public {
        (uint256[] memory rungs, uint256 trial) = _bundle(alice);
        WorldRegistry.ModeSpec memory m = _emptyMode();
        m.winCondition = 2; // EVENT_COUNT
        m.winEventClass = 2; // EV_HARVEST
        m.winEventTeam = true;
        m.harvestReward = 25;
        m.harvestTeam = true;
        m.ripenTicks = 2;
        m.tileClasses = abi.encodePacked(bytes1(0xD0)); // PLOT

        vm.prank(alice);
        uint32 id = reg.registerModeWorld(rungs, trial, 650, 100, 30, "Harvest", m);
        (, WorldRegistry.ModeSpec memory got) = reg.worldModeSpec(id);
        assertEq(got.winCondition, 2);
        assertEq(got.winEventClass, 2);
        assertTrue(got.winEventTeam);
        assertEq(got.harvestReward, 25);
        assertTrue(got.harvestTeam);
        assertEq(got.ripenTicks, 2);
    }

    // -- reserved (not-yet-built) class is registerable ----------------------
    function test_register_reserved_class_world() public {
        (uint256[] memory rungs, uint256 trial) = _bundle(alice);
        WorldRegistry.ModeSpec memory m = _emptyMode();
        // HAZARD 0xC0 + BOULDER 0x50 — engine behavior not built, but launch-enabled.
        m.tileClasses = abi.encodePacked(bytes1(0xC0), bytes1(0x50));
        vm.prank(alice);
        uint32 id = reg.registerModeWorld(rungs, trial, 650, 100, 0, "Reserved", m);
        (bool hasMode,) = reg.worldModeSpec(id);
        assertTrue(hasMode, "reserved-class world registers");
    }

    // -- immutability: no setter, re-register mints a distinct world ---------
    function test_mode_is_immutable_and_reregistration_is_new_world() public {
        (uint256[] memory rungs1, uint256 trial1) = _bundle(alice);
        WorldRegistry.ModeSpec memory m = _emptyMode();
        m.winCondition = 1;
        m.carHp = 40;
        vm.prank(alice);
        uint32 id1 = reg.registerModeWorld(rungs1, trial1, 650, 100, 200, "V1", m);

        // A different spec registered again produces a NEW worldId; id1 is unchanged.
        (uint256[] memory rungs2, uint256 trial2) = _bundle(alice);
        WorldRegistry.ModeSpec memory m2 = _emptyMode();
        m2.winCondition = 0;
        vm.prank(alice);
        uint32 id2 = reg.registerModeWorld(rungs2, trial2, 650, 100, 0, "V2", m2);
        assertTrue(id2 != id1, "re-registration is a new world, not a mutation");

        (, WorldRegistry.ModeSpec memory got1) = reg.worldModeSpec(id1);
        assertEq(got1.winCondition, 1, "original spec frozen");
        assertEq(got1.carHp, 40);
    }

    // -- validation rejections ----------------------------------------------
    // Validation runs BEFORE publisher checks, so dummy tracks are fine.
    function _dummyRungs() internal pure returns (uint256[] memory r) {
        r = new uint256[](1);
        r[0] = 1;
    }

    function test_reject_bad_win_condition() public {
        WorldRegistry.ModeSpec memory m = _emptyMode();
        m.winCondition = 3; // only 0/1/2 shipped
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(WorldRegistry.BadWinCondition.selector, uint8(3)));
        reg.registerModeWorld(_dummyRungs(), 2, 650, 100, 0, "x", m);
    }

    function test_reject_elimination_zero_hp() public {
        WorldRegistry.ModeSpec memory m = _emptyMode();
        m.winCondition = 1;
        m.carHp = 0; // ELIMINATION needs positive HP
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(WorldRegistry.BadCarHp.selector, uint8(0)));
        reg.registerModeWorld(_dummyRungs(), 2, 650, 100, 200, "x", m);
    }

    function test_reject_car_hp_over_bound() public {
        WorldRegistry.ModeSpec memory m = _emptyMode();
        m.winCondition = 1;
        m.carHp = 200; // > MAX_CAR_HP (128)
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(WorldRegistry.BadCarHp.selector, uint8(200)));
        reg.registerModeWorld(_dummyRungs(), 2, 650, 100, 200, "x", m);
    }

    function test_reject_car_hp_without_elimination() public {
        WorldRegistry.ModeSpec memory m = _emptyMode();
        m.winCondition = 0; // FINISH_ORDER
        m.carHp = 10; // HP with no elimination rule
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(WorldRegistry.BadCarHp.selector, uint8(10)));
        reg.registerModeWorld(_dummyRungs(), 2, 650, 100, 0, "x", m);
    }

    function test_reject_reward_over_bound() public {
        WorldRegistry.ModeSpec memory m = _emptyMode();
        m.harvestReward = 2000; // > MAX_EVENT_REWARD (1024)
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(WorldRegistry.BadReward.selector, int16(2000)));
        reg.registerModeWorld(_dummyRungs(), 2, 650, 100, 0, "x", m);
    }

    function test_reject_negative_reward_over_bound() public {
        WorldRegistry.ModeSpec memory m = _emptyMode();
        m.hitPenalty = -2000; // < -MAX_EVENT_REWARD
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(WorldRegistry.BadReward.selector, int16(-2000)));
        reg.registerModeWorld(_dummyRungs(), 2, 650, 100, 0, "x", m);
    }

    function test_reject_ripen_over_bound() public {
        WorldRegistry.ModeSpec memory m = _emptyMode();
        m.ripenTicks = 200; // > MAX_RIPEN_TICKS (64)
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(WorldRegistry.BadRipenTicks.selector, uint8(200)));
        reg.registerModeWorld(_dummyRungs(), 2, 650, 100, 0, "x", m);
    }

    function test_reject_event_count_zero_maxticks() public {
        WorldRegistry.ModeSpec memory m = _emptyMode();
        m.winCondition = 2;
        m.winEventClass = 2;
        vm.prank(alice);
        vm.expectRevert(WorldRegistry.BadEventCount.selector);
        reg.registerModeWorld(_dummyRungs(), 2, 650, 100, 0 /* maxTicks */, "x", m);
    }

    function test_reject_event_fields_without_event_count() public {
        WorldRegistry.ModeSpec memory m = _emptyMode();
        m.winCondition = 0; // FINISH_ORDER
        m.winEventClass = 2; // must be inert unless EVENT_COUNT
        vm.prank(alice);
        vm.expectRevert(WorldRegistry.BadEventCount.selector);
        reg.registerModeWorld(_dummyRungs(), 2, 650, 100, 0, "x", m);
    }

    function test_reject_unbound_tile_class() public {
        WorldRegistry.ModeSpec memory m = _emptyMode();
        // 0x11 is a flagged/speed byte, not a registerable CLASS (no affordance).
        m.tileClasses = abi.encodePacked(bytes1(0x11));
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(WorldRegistry.UnboundTileClass.selector, uint8(0x11)));
        reg.registerModeWorld(_dummyRungs(), 2, 650, 100, 0, "x", m);
    }

    function test_reject_too_many_tile_classes() public {
        WorldRegistry.ModeSpec memory m = _emptyMode();
        // 5 distinct valid class bytes > MAX_CUSTOM_TILE_CLASSES (4)
        m.tileClasses = abi.encodePacked(
            bytes1(0xF0), bytes1(0xE0), bytes1(0xD0), bytes1(0xC0), bytes1(0xB0)
        );
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(WorldRegistry.TooManyTileClasses.selector, uint256(5)));
        reg.registerModeWorld(_dummyRungs(), 2, 650, 100, 0, "x", m);
    }

    function test_reject_duplicate_tile_class() public {
        WorldRegistry.ModeSpec memory m = _emptyMode();
        m.tileClasses = abi.encodePacked(bytes1(0xF0), bytes1(0xF0));
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(WorldRegistry.DuplicateTileClass.selector, uint8(0xF0)));
        reg.registerModeWorld(_dummyRungs(), 2, 650, 100, 0, "x", m);
    }

    // -- inert-degrade property for not-yet-built classes (TileTable) --------
    function test_reserved_classes_degrade_to_inert_road() public pure {
        uint8[8] memory reserved =
            [uint8(0x50), 0x60, 0x70, 0x80, 0x90, 0xA0, 0xB0, 0xC0];
        for (uint256 i; i < reserved.length; i++) {
            uint8 b = reserved[i];
            assertTrue(TileTable.reservedClass(b), "is a reserved class");
            assertTrue(TileTable.registerableClass(b), "is registerable");
            // inert: NOT a wall, NOT sticky/finish/start, NOT fireable/traversable/plot
            assertFalse(TileTable.movementBlocking(b), "reserved is not a movement wall");
            assertFalse(TileTable.isWall(b));
            assertFalse(TileTable.fireable(b));
            assertFalse(TileTable.traversable(b));
            assertFalse(TileTable.isPlot(b));
            // road-like: speed clamps to 1 (its high nibble must NOT read as boost)
            assertEq(TileTable.speed(b), 1, "reserved degrades to road speed");
        }
    }

    /// A normal boost pad (0x30, speed 3) is UNAFFECTED by the reserved clamp,
    /// and a shipped affordance class stays bound (byte-exactness guard).
    function test_reserved_clamp_does_not_touch_boost_or_shipped_classes() public pure {
        assertEq(TileTable.speed(0x30), 3, "boost pad unchanged");
        assertFalse(TileTable.reservedClass(0x30), "boost pad is not a reserved class");
        assertTrue(TileTable.fireable(0xF0), "CRATE still fireable");
        assertTrue(TileTable.traversable(0xE0), "HURDLE still traversable");
        assertTrue(TileTable.isPlot(0xD0), "PLOT still a plot");
        // 0x11 (wall+something) is not a class
        assertFalse(TileTable.registerableClass(0x11));
    }

    // -- ModeCfgLib mapping onto RaceCfg -------------------------------------
    function test_applymode_maps_elimination_onto_cfg() public pure {
        WorldRegistry.ModeSpec memory m;
        m.winCondition = 1; // ELIMINATION
        m.carHp = 50;
        m.hitReward = 8;
        m.hitPenalty = 3;
        QRaceEngine.RaceCfg memory cfg;
        cfg = ModeCfgLib.applyMode(cfg, m);
        assertEq(cfg.dmHp, 50, "ELIMINATION derives via dmHp>0");
        assertEq(cfg.winCond, 0, "ELIMINATION leaves winCond auto (0)");
        assertEq(cfg.hitReward, 8);
        assertEq(cfg.hitPenalty, 3);
    }

    function test_applymode_maps_event_count_onto_cfg() public pure {
        WorldRegistry.ModeSpec memory m;
        m.winCondition = 2; // EVENT_COUNT
        m.winEventClass = 2;
        m.winEventTeam = true;
        m.harvestReward = 25;
        m.harvestTeam = true;
        m.ripenTicks = 2;
        QRaceEngine.RaceCfg memory cfg;
        cfg = ModeCfgLib.applyMode(cfg, m);
        assertEq(cfg.winCond, 2);
        assertEq(cfg.winEventClass, 2);
        assertTrue(cfg.winEventTeam);
        assertEq(cfg.harvestReward, 25);
        assertTrue(cfg.harvestRewardTeam);
        assertEq(cfg.ripenTicks, 2);
    }

    /// Applying an all-zero (plain racing) ModeSpec is a no-op: the cfg stays at
    /// its FINISH_ORDER zero-default — byte-exact legacy.
    function test_applymode_zero_spec_is_noop() public pure {
        WorldRegistry.ModeSpec memory m; // all zero
        QRaceEngine.RaceCfg memory cfg;
        cfg = ModeCfgLib.applyMode(cfg, m);
        assertEq(cfg.dmHp, 0);
        assertEq(cfg.winCond, 0);
        assertEq(cfg.crateReward, 0);
        assertEq(cfg.harvestReward, 0);
        assertEq(cfg.ripenTicks, 0);
        // CARRY v1 fields stay off too — a plain world is byte-exact legacy.
        assertFalse(cfg.carryEnabled);
        assertEq(cfg.deliverReward, 0);
        assertFalse(cfg.deliverRewardTeam);
    }

    // ======================================================================
    //  CARRY v1 (L2 step 4 extension): the pickup/deliver verb
    // ======================================================================

    // -- happy path: EVENT_COUNT delivery (CARRY) world ----------------------
    function test_register_carry_delivery_world() public {
        (uint256[] memory rungs, uint256 trial) = _bundle(alice);
        WorldRegistry.ModeSpec memory m = _emptyMode();
        m.winCondition = 2;   // EVENT_COUNT
        m.winEventClass = 3;  // EV_DELIVER (CARRY v1) — accepted BECAUSE carryEnabled
        m.carryEnabled = true;
        m.deliverReward = 40;
        m.deliverTeam = false; // INDIVIDUAL credit (#47 default)
        m.tileClasses = abi.encodePacked(bytes1(0x90), bytes1(0xA0)); // PICKUP_ITEM + BELT

        vm.prank(alice);
        uint32 id = reg.registerModeWorld(rungs, trial, 650, 100, 44, "Delivery", m);
        (bool hasMode, WorldRegistry.ModeSpec memory got) = reg.worldModeSpec(id);
        assertTrue(hasMode);
        assertEq(got.winCondition, 2);
        assertEq(got.winEventClass, 3);
        assertTrue(got.carryEnabled);
        assertEq(got.deliverReward, 40);
        assertFalse(got.deliverTeam);
    }

    // -- EV_DELIVER is accepted ONLY WITH carryEnabled -----------------------
    function test_reject_ev_deliver_without_carry() public {
        WorldRegistry.ModeSpec memory m = _emptyMode();
        m.winCondition = 2;   // EVENT_COUNT
        m.winEventClass = 3;  // EV_DELIVER
        m.carryEnabled = false; // ...but carry not armed
        vm.prank(alice);
        vm.expectRevert(WorldRegistry.CarryRequired.selector);
        reg.registerModeWorld(_dummyRungs(), 2, 650, 100, 44 /* nonzero maxTicks */, "x", m);
    }

    // -- a deliver reward with no carry mechanic is meaningless --------------
    function test_reject_deliver_reward_without_carry() public {
        WorldRegistry.ModeSpec memory m = _emptyMode();
        m.winCondition = 0;    // FINISH_ORDER
        m.deliverReward = 40;  // reward set...
        m.carryEnabled = false; // ...but no carry mechanic
        vm.prank(alice);
        vm.expectRevert(WorldRegistry.CarryRequired.selector);
        reg.registerModeWorld(_dummyRungs(), 2, 650, 100, 0, "x", m);
    }

    // -- deliverReward is bounded on BOTH signs like the other rewards -------
    function test_reject_deliver_reward_over_bound() public {
        WorldRegistry.ModeSpec memory m = _emptyMode();
        m.carryEnabled = true;
        m.deliverReward = 2000; // > MAX_EVENT_REWARD (1024)
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(WorldRegistry.BadReward.selector, int16(2000)));
        reg.registerModeWorld(_dummyRungs(), 2, 650, 100, 0, "x", m);
    }

    function test_reject_negative_deliver_reward_over_bound() public {
        WorldRegistry.ModeSpec memory m = _emptyMode();
        m.carryEnabled = true;
        m.deliverReward = -2000; // < -MAX_EVENT_REWARD
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(WorldRegistry.BadReward.selector, int16(-2000)));
        reg.registerModeWorld(_dummyRungs(), 2, 650, 100, 0, "x", m);
    }

    // -- EVENT_COUNT still bounds the event class at MAX_EVENT_CLASS (3) -----
    function test_reject_event_class_over_bound() public {
        WorldRegistry.ModeSpec memory m = _emptyMode();
        m.winCondition = 2;
        m.winEventClass = 4;   // > MAX_EVENT_CLASS (3) — no such event class
        m.carryEnabled = true;
        vm.prank(alice);
        vm.expectRevert(WorldRegistry.BadEventCount.selector);
        reg.registerModeWorld(_dummyRungs(), 2, 650, 100, 44, "x", m);
    }

    // -- applyMode maps the three CARRY fields onto the RaceCfg --------------
    function test_applymode_maps_carry_onto_cfg() public pure {
        WorldRegistry.ModeSpec memory m;
        m.winCondition = 2;   // EVENT_COUNT
        m.winEventClass = 3;  // EV_DELIVER
        m.carryEnabled = true;
        m.deliverReward = 40;
        m.deliverTeam = true;
        QRaceEngine.RaceCfg memory cfg;
        cfg = ModeCfgLib.applyMode(cfg, m);
        assertEq(cfg.winCond, 2);
        assertEq(cfg.winEventClass, 3);
        assertTrue(cfg.carryEnabled, "carry mechanic armed");
        assertEq(cfg.deliverReward, 40);
        assertTrue(cfg.deliverRewardTeam, "deliverTeam -> cfg.deliverRewardTeam");
    }
}
