// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// CARRY SIM — CARRY/HAND-OFF verb adoption measurement (research/verb-frontier.md,
// the second owner-greenlit Tier-1 verb, 2026-09-06 "adopt all we can"; the co-op
// sweep's #1 verb — contact pickup/drop that unlocks CTF/delivery/Overcooked as
// pure L2 config).
//
// The verb: ZERO new actions. Drive onto an item tile (0x90) with EMPTY hands ->
// auto-PICKUP; drive onto a deposit tile (0xA0 belt) while HOLDING -> auto-DROP +
// EV_DELIVER. The "holding" bit is the FIRST INTERNAL-STATE sense (all prior
// senses are world-relative): a TABULAR brain gets it as CARRY_HOLD_BIT (bit 16)
// in its state hash, so the SAME cell has two policies — route to items when
// empty, to the deposit when full. Route sense REUSES the plot "work ahead" flag
// value 7 (no new nibble value). Mode-gated (RaceCfg.carryEnabled, default OFF =
// byte-exact legacy). v1 items do NOT respawn (finite-item delivery). SENSE is
// tabular-only in v1; NN carry deferred (see CARRY_HOLD_BIT note).
//
// ARMS (8 rotating seeds each; TABULAR pets, like Farm2Sim — the holding bit lives
// in the tabular hash):
//   M-CAR1  LOOP LEARNABLE? single pet on a dead-end item lane + a deposit at the
//           bay (the internal-state shuttle: descend picking up, ascend to
//           deposit). Trained carry-on+reward vs an untrained control -> delivers/
//           race (getLastRaceCarry). Diagnosis: pickups vs delivers pinpoints which
//           half of the loop starves (pickup happens by driving; delivery needs the
//           holding sense to redirect).
//   M-CAR2  DIVISION OF LABOR: 2 pets, INDIVIDUAL credit (#47 default), two item
//           lanes + one shared central deposit -> do they split lanes? (#41 index,
//           lane ownership from the replay x-trajectory.)
//   M-CAR3  REGRESSION (byte-exact): a carry FIELD with carryEnabled OFF replays
//           IDENTICALLY to the same field with the carry tiles painted as plain
//           road (carry tiles are inert reserved road when off); and carry off vs
//           on on a plain corridor is replayHash-identical (the pass is inert
//           without carry tiles). Full default suite = byte-exact by construction
//           (carryEnabled defaults false, no default-suite test sets it).
//
// GATE: M-CAR1 loop closes (delivers delta over control) + zero regression
// (M-CAR3). M-CAR2 is informative, not gating.
//
// Run:  FOUNDRY_PROFILE=sims forge test --match-contract CarrySim -vv
// NB the filename ends "Sim.t.sol" so it is EXCLUDED from the default regression
// suite (no_match_path) and INCLUDED in the sims profile — a research harness.

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {ReplayLog} from "./ReplayLog.sol";

contract CarrySim is Test {
    TrackManager tm;
    QRaceEngine engine;

    uint16 constant TICKS = 44;
    uint32 constant EVALS = 8;

    // L2 mode selectors (QRaceEngine internal constants, mirrored as literals):
    uint8 constant WIN_EVENT_COUNT = 2;
    uint8 constant EV_DELIVER = 3;
    int16 constant DREWARD = 40; // EV_DELIVER amount (must dominate the small
                                 // finish-progress gradient the come-back pays)

    // tile bytes
    uint8 constant WALL = 0x11;
    uint8 constant ROAD = 0x10;
    uint8 constant START = 0x18;
    uint8 constant FIN = 0x14;
    uint8 constant ITEM = 0x90;    // TileTable.PICKUP_ITEM
    uint8 constant DEPOT = 0xA0;   // TileTable.BELT (DEPOSIT-ON-ROUTE)

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
    }

    // ---- track painters (external self-calls relieve the via_ir stack) --------

    function _set(bytes memory t, uint256 w, uint256 x, uint256 y, uint8 b) internal pure {
        t[y * w + x] = bytes1(b);
    }

    /// M-CAR1 SHUTTLE (3 wide x 8): a 1-wide vertical dead-end lane. Deposit at the
    /// top bay (row1), start below it (row2), 3 items down the lane (rows 3-5),
    /// finish ANCHOR at the dead end (row6, noFinish under EVENT_COUNT). Finish at
    /// the bottom makes DESCENDING (toward items) +progress; the come-back to the
    /// deposit pays a small -progress the +DREWARD delivery dominates. If `carryTile`
    /// is false the item/deposit cells are painted plain ROAD (the M-CAR3 baseline).
    function _shuttle(bool carryTile) external returns (uint256 id) {
        uint8 w = 3; uint8 h = 8;
        bytes memory t = new bytes(uint256(w) * h);
        for (uint256 i; i < t.length; i++) t[i] = bytes1(WALL);
        _set(t, w, 1, 1, carryTile ? DEPOT : ROAD); // deposit bay
        _set(t, w, 1, 2, START);
        _set(t, w, 1, 3, carryTile ? ITEM : ROAD);
        _set(t, w, 1, 4, carryTile ? ITEM : ROAD);
        _set(t, w, 1, 5, carryTile ? ITEM : ROAD);
        _set(t, w, 1, 6, FIN);                        // BFS anchor (dead end)
        id = tm.addTrack(w, h, t);
    }

    /// M-CAR2 TWO-LANE (9 wide x 7): two 1-wide dead-end item lanes (x=2 left, x=6
    /// right, rows 2-5) hanging off a top corridor (row1), with ONE shared deposit
    /// at the corridor center (x=4) and two starts adjacent at x=3,5 (the #41 "do
    /// adjacent pets split?" test). Finish anchor is a 1-cell stub at (4,2) directly
    /// below the deposit — CENTERED so the progress gradient is symmetric between
    /// the two lanes (no lane bias). 8 items (4/lane).
    ///   x: 012345678
    function _twoLane() external returns (uint256 id) {
        uint8 w = 9; uint8 h = 7;
        bytes memory t = new bytes(uint256(w) * h);
        for (uint256 i; i < t.length; i++) t[i] = bytes1(WALL);
        // corridor row1: x=1..7 open
        for (uint256 x = 1; x <= 7; x++) _set(t, w, x, 1, ROAD);
        _set(t, w, 3, 1, START);
        _set(t, w, 5, 1, START);
        _set(t, w, 4, 1, DEPOT);          // shared deposit (center)
        _set(t, w, 4, 2, FIN);            // centered BFS anchor stub
        for (uint256 y = 2; y <= 5; y++) { // item lanes
            _set(t, w, 2, y, ITEM);
            _set(t, w, 6, y, ITEM);
        }
        id = tm.addTrack(w, h, t);
    }

    // ---- training / eval (tabular movers; the holding bit lives in the hash) ----

    function _carryCfg(uint32 seed, bool training, uint8 eps, uint8 nCars, bool team)
        internal pure returns (QRaceEngine.RaceCfg memory cfg)
    {
        cfg.training = training;
        cfg.seed = seed;
        cfg.maxTicks = TICKS;
        cfg.alphaPpm = 100_000;
        cfg.carryEnabled = true;
        cfg.deliverReward = DREWARD;
        cfg.deliverRewardTeam = team;           // false = INDIVIDUAL (#47 default)
        cfg.winCond = WIN_EVENT_COUNT;
        cfg.winEventClass = EV_DELIVER;
        cfg.winEventTeam = team;
        if (training) {
            cfg.raceEps = new uint8[](0);
            cfg.decay = true;
        } else {
            cfg.raceEps = new uint8[](nCars);
            for (uint256 i; i < nCars; i++) cfg.raceEps[i] = eps;
        }
    }

    /// Train one or two tabular pets on `trk` with carry on (or, when reward=false,
    /// carry mechanic on but deliverReward 0 — the no-signal control).
    function _train(uint256[] memory ids, uint256 trk, uint32 seedBase, uint32 n, bool team, bool reward)
        external
    {
        for (uint32 s; s < n; s++) {
            QRaceEngine.RaceCfg memory cfg = _carryCfg(seedBase + s * 137, true, 0, uint8(ids.length), team);
            uint256 drop = uint256(s) * 8 / 10;
            cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            if (!reward) { cfg.deliverReward = 0; } // no-signal control
            engine.runRace(address(this), ids, trk, cfg);
        }
    }

    struct Agg {
        uint32 pickups0; uint32 delivers0;
        uint32 pickups1; uint32 delivers1;
        uint32 left0; uint32 right0;   // lane ticks (x-column) per car (M-CAR2)
        uint32 left1; uint32 right1;
    }

    /// EVALS frozen-policy races; delivers/pickups from getLastRaceCarry, lane
    /// occupancy from the replay x-trajectory (x==2 left lane, x==6 right lane).
    function _eval(uint256[] memory ids, uint256 trk, uint32 seedBase, bool team, bool decodeLanes)
        external returns (Agg memory a)
    {
        uint256 nc = ids.length;
        for (uint32 e; e < EVALS; e++) {
            QRaceEngine.RaceCfg memory cfg = _carryCfg(seedBase + e * 7919, false, 8, uint8(nc), team);
            if (decodeLanes) vm.recordLogs();
            engine.runRace(address(this), ids, trk, cfg);
            (uint16[] memory pk, uint16[] memory dv) = engine.getLastRaceCarry(address(this));
            a.pickups0 += pk[0]; a.delivers0 += dv[0];
            if (nc == 2) { a.pickups1 += pk[1]; a.delivers1 += dv[1]; }
            if (decodeLanes) {
                (,, bytes memory pbp,) = ReplayLog.last(vm.getRecordedLogs());
                // decode in its OWN external frame (via_ir stack relief)
                (uint32 l0, uint32 r0, uint32 l1, uint32 r1) = this._lanes(pbp, nc);
                a.left0 += l0; a.right0 += r0; a.left1 += l1; a.right1 += r1;
            }
        }
    }

    /// Lane occupancy from the replay x-trajectory (x==2 left lane, x==6 right
    /// lane), per car. External so its loop locals stay off the _eval frame.
    function _lanes(bytes memory pbp, uint256 nc)
        external pure returns (uint32 l0, uint32 r0, uint32 l1, uint32 r1)
    {
        uint256 snaps = pbp.length / (3 * nc);
        for (uint256 tks = 1; tks < snaps; tks++) {
            for (uint256 c; c < nc; c++) {
                uint8 x = uint8(pbp[(tks * nc + c) * 3]);
                if (x == 2) { if (c == 0) l0++; else l1++; }
                else if (x == 6) { if (c == 0) r0++; else r1++; }
            }
        }
    }

    /// One frozen race -> replayHash (M-CAR3). `carry` toggles the mechanic.
    function _hashRace(uint256 id0, uint256 trk, bool carry, uint32 seed) external returns (bytes32 h) {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id0;
        QRaceEngine.RaceCfg memory cfg;
        cfg.raceEps = new uint8[](1);
        cfg.seed = seed;
        cfg.maxTicks = TICKS;
        cfg.carryEnabled = carry;              // NB no winCond/reward: pure movement
        engine.runRace(address(this), ids, trk, cfg);
        (,,,,, bytes32 replayHash,,,) = engine.getLastRace(address(this));
        h = replayHash;
    }

    // ==========================================================================
    //  THE MEASUREMENT
    // ==========================================================================

    // Each arm is an external self-call so its locals live in their OWN frame —
    // the via_ir stack-relief pattern (one big test function overflowed the stack).
    function test_carry_measure() public {
        this._car1();
        this._car2();
        this._car3();
    }

    /// M-CAR1: does the pickup->deliver loop CLOSE for a single internal-state pet?
    function _car1() external {
        uint256 shut = this._shuttle(true);
        console2.log("=== M-CAR1: does the CARRY LOOP CLOSE? (single-pet shuttle) ===");
        uint256[] memory one = new uint256[](1);
        one[0] = 81_001;
        this._train(one, shut, 30_000, 2500, false, true);
        Agg memory trained = this._eval(one, shut, 0x5000, false, false);
        uint256[] memory ctl = new uint256[](1);
        ctl[0] = 81_009; // UNTRAINED control (empty Q)
        Agg memory control = this._eval(ctl, shut, 0x5000, false, false);
        uint256[] memory ns = new uint256[](1);
        ns[0] = 81_002; // mechanic on but NO delivery signal in training
        this._train(ns, shut, 31_000, 2500, false, false);
        Agg memory noSignal = this._eval(ns, shut, 0x5000, false, false);

        console2.log(string.concat("  TRAINED   pickups=", vm.toString(trained.pickups0),
            " delivers=", vm.toString(trained.delivers0), "/", vm.toString(EVALS), " races"));
        console2.log(string.concat("  UNTRAINED pickups=", vm.toString(control.pickups0),
            " delivers=", vm.toString(control.delivers0)));
        console2.log(string.concat("  NO-SIGNAL pickups=", vm.toString(noSignal.pickups0),
            " delivers=", vm.toString(noSignal.delivers0)));
        // Loop-diagnosis: pickups>0 & delivers==0 => delivery half starves (holding-
        // redirect not learned); pickups==0 => pickup half starves.
        assertGt(trained.pickups0, 0, "M-CAR1: pickup half never fired");
        assertGt(trained.delivers0, control.delivers0, "M-CAR1: loop did not close over the untrained control");
    }

    /// M-CAR2: 2 pets, individual credit, two lanes — do they split (lane ownership)?
    function _car2() external {
        console2.log("=== M-CAR2: DIVISION OF LABOR (2 pets, INDIVIDUAL credit, 2 lanes) ===");
        uint256 tl = this._twoLane();
        uint256[] memory two = new uint256[](2);
        two[0] = 82_001; two[1] = 82_002;
        this._train(two, tl, 40_000, 2500, false, true); // individual credit
        Agg memory dl = this._eval(two, tl, 0x6000, false, true);
        bool ownership = (dl.delivers0 > 0 && dl.delivers1 > 0)
            && ((dl.left0 >= dl.right0) != (dl.left1 >= dl.right1));
        console2.log(string.concat("  car0 delivers=", vm.toString(dl.delivers0),
            " laneL=", vm.toString(dl.left0), " laneR=", vm.toString(dl.right0)));
        console2.log(string.concat("  car1 delivers=", vm.toString(dl.delivers1),
            " laneL=", vm.toString(dl.left1), " laneR=", vm.toString(dl.right1)));
        console2.log(string.concat("  team delivers=", vm.toString(dl.delivers0 + dl.delivers1),
            " laneOwnership=", ownership ? "YES" : "no"));
    }

    /// M-CAR3: byte-exact regression when carry is OFF.
    function _car3() external {
        console2.log("=== M-CAR3: REGRESSION (byte-exact) ===");
        uint256 shut = this._shuttle(true);      // carry tiles present
        uint256 shutRoad = this._shuttle(false); // same field, carry tiles -> road
        // (a) carry FIELD with carry OFF == the SAME field painted plain road.
        bytes32 hCarryOff = this._hashRace(81_001, shut, false, 0x7001);
        bytes32 hRoad = this._hashRace(81_001, shutRoad, false, 0x7001);
        console2.log(string.concat("  carry-field OFF=", vm.toString(hCarryOff), " road-field=", vm.toString(hRoad)));
        assertEq(hCarryOff, hRoad, "M-CAR3: carry tiles are not inert road when carry OFF");
        // (b) carry off vs on on a plain corridor (no carry tiles) -> identical.
        bytes32 hOff = this._hashRace(81_001, shutRoad, false, 0x7002);
        bytes32 hOn = this._hashRace(81_001, shutRoad, true, 0x7002);
        console2.log(string.concat("  plain OFF=", vm.toString(hOff), " ON=", vm.toString(hOn)));
        assertEq(hOff, hOn, "M-CAR3: carry pass mutated a carry-free replay");
    }
}
