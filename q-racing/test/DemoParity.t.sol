// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// DEMO-ENGINE DIFFERENTIAL HARNESS — Solidity side.
//
// Each test_parity_* scenario drives the REAL TrackManager + QRaceEngine through
// a deterministic op sequence (track adds, brain-kind switches, PROMOTE, breeding,
// training + eval races under every mode the engine can run) and appends one
// JSON object per op — its INPUTS and the contract's OUTPUTS — to
//     test/parity/out/<scenario>.jsonl
// The node side (test/demo-parity.js) replays each op-log through the demo's JS
// twin (demo/engine.js ENGINE.chain) and compares every output byte: track
// progress/starts/par, replay bytes (pbp/rps), RaceReplay modeFlags/ripenTicks,
// replayHash, ranks/steps/finish flags, every per-mode readout, and the full
// brain state after each phase (tabular rows in qStates order, packed NN words,
// RPS/Blotto duel brains + records).
//
// RUN (from q-racing/):
//   forge test --offline --match-path test/DemoParity.t.sol     # writes the JSONL
//   node test/demo-parity.js                                    # compares
// Not a regression gate by itself (it asserts nothing about behavior); the
// comparison is the node script's exit code.

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {WorldRegistry, ModeCfgLib} from "../src/WorldRegistry.sol";
import {TrackData} from "../script/TrackData.sol";
import {WorldBuilder} from "../script/WorldBuilder.sol";
import {ReplayLog} from "./ReplayLog.sol";
import {DailyMazeSpec, DailyMazeLib} from "../src/DailyMazeSpec.sol";
import {WorldFamilyGen} from "../src/WorldFamilyGen.sol";
import {WorldMazeGen, ClassMaze} from "../src/WorldMazeGen.sol";
import {DailySpecs} from "../script/DailySpecs.sol";
import {WorldDailyMaze} from "../src/WorldDailyMaze.sol";

contract DemoParityTest is Test {
    TrackManager tm;
    QRaceEngine engine;
    string path;
    address constant PLAYER = address(0xBEEF);

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
    }

    // ================================================================ writer
    function _open(string memory name) internal {
        path = string.concat("test/parity/out/", name, ".jsonl");
        vm.writeFile(path, "");
    }

    function _line(string memory s) internal {
        vm.writeLine(path, s);
    }

    function _q(string memory s) internal pure returns (string memory) {
        return string.concat("\"", s, "\"");
    }

    function _b(bool v) internal pure returns (string memory) {
        return v ? "true" : "false";
    }

    function _u(uint256 v) internal pure returns (string memory) {
        return vm.toString(v);
    }

    function _i(int256 v) internal pure returns (string memory) {
        return vm.toString(v);
    }

    function _hex(bytes memory b) internal pure returns (string memory) {
        return _q(vm.toString(b));
    }

    function _u16s(uint16[] memory a) internal view returns (string memory s) {
        s = "[";
        for (uint256 i; i < a.length; i++) s = string.concat(s, i == 0 ? "" : ",", _u(a[i]));
        s = string.concat(s, "]");
    }

    function _u8s(uint8[] memory a) internal view returns (string memory s) {
        s = "[";
        for (uint256 i; i < a.length; i++) s = string.concat(s, i == 0 ? "" : ",", _u(a[i]));
        s = string.concat(s, "]");
    }

    function _ids(uint256[] memory a) internal view returns (string memory s) {
        s = "[";
        for (uint256 i; i < a.length; i++) s = string.concat(s, i == 0 ? "" : ",", _q(_u(a[i])));
        s = string.concat(s, "]");
    }

    // ================================================================ tracks
    function _logTrack(uint256 id) internal {
        (uint8 w, uint8 h, uint16 fastest, bytes memory tiles, bytes memory prog, bytes memory starts) = tm.getTrack(id);
        bytes memory ext = tm.trackExt(id);
        string memory s = string.concat(
            "{\"op\":\"", ext.length == 0 ? "addTrack" : "addRealmTrack", "\",\"w\":", _u(w), ",\"h\":", _u(h),
            ",\"tiles\":", _hex(tiles), ",\"ext\":", _hex(ext)
        );
        s = string.concat(
            s, ",\"out\":{\"id\":", _u(id), ",\"fastest\":", _u(fastest), ",\"progress\":", _hex(prog),
            ",\"starts\":", _hex(starts), ",\"equi\":", _b(tm.equidistantStarts(id)), "}}"
        );
        _line(s);
    }

    function _track(uint8 w, uint8 h, bytes memory t) internal returns (uint256 id) {
        id = tm.addTrack(w, h, t);
        _logTrack(id);
    }

    /// Build a track from ASCII rows: '#' wall 0x11, '.' road 0x10, 'S' start 0x18,
    /// 'F' finish 0x14, 'g' goo 0x12, 'b' boost 0x30, 'p' paint 0x00, 'C' crate
    /// 0xF0, 'N' nova crate 0xF1, 'H' hurdle 0xE0, 'D' plot 0xD0, 'I' item 0x90,
    /// 'A' deposit 0xA0, '5'..'9','a'..'c' reserved 0x50..0xC0.
    function _ascii(string[] memory rows) internal returns (uint256 id) {
        uint8 h = uint8(rows.length);
        uint8 w = uint8(bytes(rows[0]).length);
        bytes memory t = new bytes(uint256(w) * h);
        for (uint256 y; y < h; y++) {
            bytes memory r = bytes(rows[y]);
            require(r.length == w, "row len");
            for (uint256 x; x < w; x++) t[y * w + x] = bytes1(_glyph(r[x]));
        }
        id = _track(w, h, t);
    }

    function _glyph(bytes1 c) internal pure returns (uint8) {
        if (c == "#") return 0x11;
        if (c == ".") return 0x10;
        if (c == "S") return 0x18;
        if (c == "F") return 0x14;
        if (c == "g") return 0x12;
        if (c == "b") return 0x30;
        if (c == "p") return 0x00;
        if (c == "C") return 0xF0;
        if (c == "N") return 0xF1;
        if (c == "H") return 0xE0;
        if (c == "D") return 0xD0;
        if (c == "I") return 0x90;
        if (c == "A") return 0xA0;
        if (c == "5") return 0x50;
        if (c == "6") return 0x60;
        if (c == "7") return 0x70;
        if (c == "8") return 0x80;
        if (c == "9") return 0x90;
        if (c == "a") return 0xA0;
        if (c == "c") return 0xC0;
        if (c == "r") return 0xB0;
        revert("glyph");
    }

    // ================================================================ brains
    function _setKind(uint256 id, uint8 kind, uint32 seed) internal {
        engine.setBrainKind(id, kind, seed);
        _line(string.concat(
            "{\"op\":\"setBrainKind\",\"id\":", _q(_u(id)), ",\"kind\":", _u(kind), ",\"seed\":", _u(seed), "}"
        ));
        _dumpNN(id);
    }

    function _promote(uint256 parent, uint256 child, uint32 seed, bool toDodge) internal {
        if (toDodge) engine.promoteToDodge(parent, child, seed);
        else engine.promoteBrain(parent, child, seed);
        _line(string.concat(
            "{\"op\":\"", toDodge ? "promoteToDodge" : "promoteBrain", "\",\"parent\":", _q(_u(parent)),
            ",\"child\":", _q(_u(child)), ",\"seed\":", _u(seed), "}"
        ));
        _dumpNN(child);
    }

    function _breed(uint256 a, uint256 b, uint256 child, uint32 seed, uint8 mut, uint8 inh) internal {
        engine.breedBrains(a, b, child, seed, mut, inh);
        _line(string.concat(
            "{\"op\":\"breedBrains\",\"a\":", _q(_u(a)), ",\"b\":", _q(_u(b)), ",\"child\":", _q(_u(child)),
            ",\"seed\":", _u(seed), ",\"mut\":", _u(mut), ",\"inh\":", _u(inh), "}"
        ));
        _dumpBrain(child);
    }

    function _dumpNN(uint256 id) internal {
        (uint8 kind, uint256[] memory words) = engine.getNNBrain(id);
        string memory s = "[";
        for (uint256 i; i < words.length; i++) s = string.concat(s, i == 0 ? "" : ",", _q(vm.toString(bytes32(words[i]))));
        _line(string.concat(
            "{\"op\":\"checkNN\",\"id\":", _q(_u(id)), ",\"out\":{\"kind\":", _u(kind), ",\"words\":", s, "]}}"
        ));
    }

    function _dumpBrain(uint256 id) internal {
        (uint32[] memory hs, uint32[] memory qs) = engine.getBrain(id);
        string memory a = "[";
        string memory b = "[";
        for (uint256 i; i < hs.length; i++) {
            a = string.concat(a, i == 0 ? "" : ",", _u(hs[i]));
            b = string.concat(b, i == 0 ? "" : ",", _u(qs[i]));
        }
        (uint32 seen, uint32 conf, uint32 walls) = engine.brainStats(id);
        _line(string.concat(
            "{\"op\":\"checkBrain\",\"id\":", _q(_u(id)), ",\"out\":{\"hashes\":", a, "],\"packed\":", b,
            "],\"stats\":[", _u(seen), ",", string.concat(_u(conf), ",", _u(walls), "]}}")
        ));
    }

    function _dumpDuel(uint256 id) internal {
        (int8[3][4] memory rt, uint32 w, uint32 l, uint32 d) = engine.getRpsBrain(id);
        (int8[8][9] memory bt,,,) = engine.getBlotBrain(id);
        string memory s = "[";
        for (uint256 st; st < 4; st++) {
            for (uint256 k; k < 3; k++) s = string.concat(s, (st == 0 && k == 0) ? "" : ",", _i(rt[st][k]));
        }
        s = string.concat(s, "],\"blot\":[");
        for (uint256 st; st < 9; st++) {
            for (uint256 k; k < 8; k++) s = string.concat(s, (st == 0 && k == 0) ? "" : ",", _i(bt[st][k]));
        }
        _line(string.concat(
            "{\"op\":\"checkDuel\",\"id\":", _q(_u(id)), ",\"out\":{\"rps\":", s, "],\"rec\":[",
            _u(w), ",", string.concat(_u(l), ",", _u(d), "]}}")
        ));
    }

    function _qrow(uint256 id, uint32 hash) internal {
        uint8 kind = engine.brainKind(id);
        string memory s = "[";
        if (kind == 3) {
            int8[9] memory q = engine.nnQRow9(id, hash);
            for (uint256 k; k < 9; k++) s = string.concat(s, k == 0 ? "" : ",", _i(q[k]));
        } else if (kind == 4) {
            int8[10] memory q = engine.nnQRow10(id, hash);
            for (uint256 k; k < 10; k++) s = string.concat(s, k == 0 ? "" : ",", _i(q[k]));
        } else {
            int8[4] memory q = engine.nnQRow(id, hash);
            for (uint256 k; k < 4; k++) s = string.concat(s, k == 0 ? "" : ",", _i(q[k]));
        }
        _line(string.concat(
            "{\"op\":\"checkQRow\",\"id\":", _q(_u(id)), ",\"hash\":", _u(hash), ",\"out\":", s, "]}"
        ));
    }

    function _duelOnce(uint256 a, uint256 b, uint32 seed, uint8 game, bool bo3, uint8 rm, uint8 fm, uint8 nm, uint8 fa, uint8 fb)
        internal
    {
        bool aw = engine.duelOnce(a, b, seed, game, bo3, rm, fm, nm, fa, fb);
        _line(string.concat(
            "{\"op\":\"duelOnce\",\"a\":", _q(_u(a)), ",\"b\":", _q(_u(b)), ",\"seed\":", _u(seed),
            string.concat(",\"game\":", _u(game), ",\"bo3\":", _b(bo3), ",\"masks\":[", _u(rm), ",", _u(fm)),
            string.concat(",", _u(nm), ",", _u(fa), ",", _u(fb), "],\"out\":", _b(aw), "}")
        ));
    }

    function _reset(uint256 id) internal {
        engine.resetBrain(id);
        _line(string.concat("{\"op\":\"resetBrain\",\"id\":", _q(_u(id)), "}"));
    }

    function _dumpAll(uint256[] memory ids) internal {
        for (uint256 i; i < ids.length; i++) {
            if (engine.brainKind(ids[i]) == 0) _dumpBrain(ids[i]);
            else _dumpNN(ids[i]);
            _dumpDuel(ids[i]);
        }
    }

    // ================================================================ races
    function _cfgJson(QRaceEngine.RaceCfg memory c) internal view returns (string memory s) {
        s = string.concat(
            "{\"training\":", _b(c.training), ",\"epsPct\":", _u(c.epsPct), ",\"decay\":", _b(c.decay),
            ",\"raceEps\":", _u8s(c.raceEps), ",\"maxTicks\":", _u(c.maxTicks), ",\"seed\":", _u(c.seed)
        );
        s = string.concat(
            s, ",\"alphaPpm\":", _u(c.alphaPpm), ",\"tierTag\":", _u(c.tierTag), ",\"opponentSense\":",
            _b(c.opponentSense), ",\"contentionMode\":", _u(c.contentionMode), ",\"noContactTiles\":",
            _u(c.noContactTiles)
        );
        s = string.concat(
            s, ",\"bo3Duels\":", _b(c.bo3Duels), ",\"duelGame\":", _u(c.duelGame), ",\"meritTrace\":",
            _b(c.meritTrace), ",\"noLearnMask\":", _u(c.noLearnMask), ",\"nnExtInputs\":", _b(c.nnExtInputs)
        );
        s = string.concat(
            s, ",\"nnTrainMask\":", _u(c.nnTrainMask), ",\"crateReward\":", _i(c.crateReward),
            ",\"crateRewardTeam\":", _b(c.crateRewardTeam), ",\"dmHp\":", _u(c.dmHp), ",\"hitReward\":",
            _i(c.hitReward)
        );
        s = string.concat(
            s, ",\"hitPenalty\":", _i(c.hitPenalty), ",\"dmStunNoHist\":", _b(c.dmStunNoHist),
            ",\"harvestReward\":", _i(c.harvestReward), ",\"harvestRewardTeam\":", _b(c.harvestRewardTeam),
            ",\"ripenTicks\":", _u(c.ripenTicks)
        );
        s = string.concat(
            s, ",\"winCond\":", _u(c.winCond), ",\"winEventClass\":", _u(c.winEventClass), ",\"winEventTeam\":",
            _b(c.winEventTeam), ",\"ramEnabled\":", _b(c.ramEnabled), ",\"carryEnabled\":", _b(c.carryEnabled)
        );
        s = string.concat(
            s, ",\"deliverReward\":", _i(c.deliverReward), ",\"deliverRewardTeam\":", _b(c.deliverRewardTeam),
            ",\"draftEnabled\":", _b(c.draftEnabled), "}"
        );
    }

    function _replayJson(Vm.Log[] memory logs) internal view returns (string memory) {
        (uint16 ticks, uint8 numCars, bytes memory pbp, bytes memory rps) = ReplayLog.last(logs);
        (uint8 mf, uint8 rt) = ReplayLog.lastMode(logs);
        return string.concat(
            "\"ticks\":", _u(ticks), ",\"numCars\":", _u(numCars), ",\"pbp\":", _hex(pbp), ",\"rps\":", _hex(rps),
            ",\"modeFlags\":", _u(mf), ",\"ripenTicks\":", _u(rt)
        );
    }

    function _lastRaceJson() internal view returns (string memory) {
        (uint8 tierTag, bool training, uint16 ticks, uint8 numCars, uint8 subjectRank, bytes32 rh,
            bytes memory rankIdx, uint16[] memory steps, bytes memory fin) = engine.getLastRace(PLAYER);
        return string.concat(
            ",\"lr\":{\"tierTag\":", _u(tierTag), ",\"training\":", _b(training), ",\"ticks\":", _u(ticks),
            ",\"numCars\":", _u(numCars), ",\"subjectRank\":", _u(subjectRank), string.concat(
                ",\"replayHash\":", _q(vm.toString(rh)), ",\"rankIdx\":", _hex(rankIdx), ",\"steps\":", _u16s(steps),
                ",\"fin\":", _hex(fin), "}"
            )
        );
    }

    function _readoutJson() internal view returns (string memory s) {
        (uint16[] memory hits, bytes memory alive, uint16[] memory outTick) = engine.getLastRaceDm(PLAYER);
        (uint16[] memory pk, uint16[] memory dv) = engine.getLastRaceCarry(PLAYER);
        s = string.concat(
            ",\"ro\":{\"dmHits\":", _u16s(hits), ",\"dmAlive\":", _hex(alive), ",\"dmOutTick\":", _u16s(outTick),
            ",\"harvests\":", _u16s(engine.getLastRaceHarvest(PLAYER)), ",\"rams\":", _u16s(engine.getLastRaceRams(PLAYER))
        );
        s = string.concat(
            s, ",\"pickups\":", _u16s(pk), ",\"delivers\":", _u16s(dv), ",\"drafts\":",
            _u16s(engine.getLastRaceDrafts(PLAYER)), "}"
        );
    }

    function _race(uint256[] memory ids, uint256 trackId, QRaceEngine.RaceCfg memory cfg) internal {
        vm.recordLogs();
        (uint8 rank, bool fin, uint16 steps) = engine.runRace(PLAYER, ids, trackId, cfg);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        string memory s = string.concat(
            "{\"op\":\"race\",\"ids\":", _ids(ids), ",\"track\":", _u(trackId), ",\"cfg\":", _cfgJson(cfg),
            ",\"out\":{\"ret\":[", _u(rank), ",", _b(fin), ",", _u(steps), "],"
        );
        s = string.concat(s, _replayJson(logs), _lastRaceJson(), _readoutJson(), "}}");
        _line(s);
    }

    // ================================================================ cfgs
    function _train(uint32 seed, uint8 eps, uint32 alpha) internal pure returns (QRaceEngine.RaceCfg memory c) {
        c.training = true;
        c.epsPct = eps;
        c.decay = true;
        c.raceEps = new uint8[](0);
        c.seed = seed;
        c.alphaPpm = alpha;
    }

    function _eval(uint32 seed, uint8[] memory eps) internal pure returns (QRaceEngine.RaceCfg memory c) {
        c.raceEps = eps;
        c.seed = seed;
        c.duelGame = 1;
    }

    function _one(uint256 a) internal pure returns (uint256[] memory r) {
        r = new uint256[](1);
        r[0] = a;
    }

    function _two(uint256 a, uint256 b) internal pure returns (uint256[] memory r) {
        r = new uint256[](2);
        r[0] = a;
        r[1] = b;
    }

    function _four(uint256 a, uint256 b, uint256 c, uint256 d) internal pure returns (uint256[] memory r) {
        r = new uint256[](4);
        r[0] = a;
        r[1] = b;
        r[2] = c;
        r[3] = d;
    }

    function _eps(uint8 a, uint8 b, uint8 c, uint8 d, uint256 n) internal pure returns (uint8[] memory r) {
        r = new uint8[](n);
        if (n > 0) r[0] = a;
        if (n > 1) r[1] = b;
        if (n > 2) r[2] = c;
        if (n > 3) r[3] = d;
    }

    function _petEps(uint256 r) internal pure returns (uint8) {
        uint256 drop = r * 4 / 10;
        return uint8(drop >= 75 ? 15 : 90 - drop);
    }

    // ============================================================ scenarios

    /// 1. W1 "Movement" content, TABULAR brains: PocketGP-shaped training
    /// (eps schedule, decay, alpha 0.1) across ROOKIE + a W1 ladder + a venturi
    /// ring, then 4-car eval races under every duel/contention knob (Lane Blotto,
    /// single-throw RPS, bo3, D14 merit, D15 no-contact, meritTrace, D12
    /// opponentSense), a multi-car TRAINING race, retired noLearnMask, and a
    /// young-brain breed.
    function test_parity_w1_tabular() public {
        _open("w1_tabular");
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        uint256 rookie = _track(w, h, tiles);
        uint256 ladder = WorldBuilder._buildLadder(tm, 3, 0xB2);
        _logTrack(ladder);
        uint256 ring = WorldBuilder._buildVenturi(tm, 0x0A);
        _logTrack(ring);
        uint256[3] memory rot = [rookie, ladder, ring];
        for (uint32 r; r < 36; r++) {
            _race(_one(1001), rot[r % 3], _train(5000 + r * 137, _petEps(r), 100_000));
        }
        for (uint32 r; r < 10; r++) {
            _race(_one(2001), rookie, _train(900 + r * 137, 60, 130_000));
            _race(_one(2002), rookie, _train(700 + r * 137, 90, 0));
        }
        _w1Evals(rookie, ladder, ring);
    }

    /// test_parity_w1_tabular's eval + multi-car + breed tail, in its own frame
    /// (via_ir stack headroom: the one-function version sat 1 slot from
    /// stack-too-deep depending on the compile set).
    function _w1Evals(uint256 rookie, uint256 ladder, uint256 ring) internal {
        uint256[] memory four = _four(1001, 2001, 2002, 2003);
        QRaceEngine.RaceCfg memory c = _eval(4242, _eps(3, 6, 6, 6, 4));
        _race(four, rookie, c);
        c.seed = 99; c.duelGame = 0; _race(four, rookie, c);
        c.seed = 7; c.bo3Duels = true; _race(four, rookie, c);
        c.seed = 8; c.bo3Duels = false; c.duelGame = 1; c.contentionMode = 1; c.meritTrace = true; _race(four, rookie, c);
        c.seed = 9; c.contentionMode = 0; c.noContactTiles = 2; c.opponentSense = true; _race(four, ladder, c);
        c.seed = 10; c.noContactTiles = 0; c.noLearnMask = 1; c.tierTag = 3; _race(four, ring, c);
        this.w1Multi(rookie, ladder);
        _dumpAll(four);
        _w1Breeds(rookie);
    }

    /// public + called through `this` so via_ir cannot inline it back into
    /// _w1Evals (the merged frame is 1 slot too deep on some compile sets).
    function w1Multi(uint256 rookie, uint256 ladder) public {
        // multi-car TRAINING race (shared duel + Q updates, D13 rotation off: ROOKIE is unequal)
        QRaceEngine.RaceCfg memory t = _train(31337, 40, 100_000);
        t.opponentSense = true;
        t.duelGame = 1;
        _race(_two(1001, 2001), rookie, t);
        t.seed = 31338; t.maxTicks = 30; t.decay = false; t.duelGame = 0;
        _race(_four(2001, 2002, 2003, 1001), ladder, t);
    }

    function _w1Breeds(uint256 rookie) internal {
        _breed(1001, 2001, 3001, 0xC0FFEE, 15, 40);
        _breed(2001, 2002, 3002, 12345, 0, 100);
        _dumpDuel(3001);
        _reset(2002);
        _dumpBrain(2002);
        _race(_one(2002), rookie, _train(1, 90, 100_000));
        _dumpBrain(2002);
    }

    /// 2. NN brains (kind 1 linear head, kind 2 MLP): structured init via keccak,
    /// TD training (alpha 6,250 = PocketGP.NN_ALPHA_PPM) with and without the
    /// Tier A/C ext senses, NN breeding, a mixed-kind eval race, and a REALM
    /// track (ext world channels).
    function test_parity_nn() public {
        _open("nn");
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        uint256 rookie = _track(w, h, tiles);
        uint256 ladder = WorldBuilder._buildLadder(tm, 1, 0xA1);
        _logTrack(ladder);
        _setKind(4001, 2, 11);
        _setKind(4002, 1, 12);
        for (uint32 r; r < 14; r++) {
            QRaceEngine.RaceCfg memory c = _train(600 + r * 137, _petEps(r * 10), 6_250);
            c.nnExtInputs = r % 2 == 1;
            _race(_one(4001), r % 3 == 2 ? ladder : rookie, c);
            _race(_one(4002), rookie, _train(1600 + r * 137, 70, 100_000));
        }
        _dumpNN(4001);
        _dumpNN(4002);
        // head-only (nnTrainMask 0x0F) kind-2 regime: W1 frozen, W2 trains
        QRaceEngine.RaceCfg memory ho = _train(8080, 40, 6_250);
        ho.nnTrainMask = 0x0F;
        _race(_one(4001), ladder, ho);
        ho.nnTrainMask = 0x05;
        ho.seed = 8081;
        _race(_one(4001), rookie, ho);
        _dumpNN(4001);
        _qrow(4001, 0x4444);
        _qrow(4001, 0x1040);
        _qrow(4002, 0x0404);
        _qrow(4002, 0x6453);
        // two-car NN training with opponent sense + ext (Tier C)
        QRaceEngine.RaceCfg memory t = _train(4444, 50, 6_250);
        t.opponentSense = true;
        t.nnExtInputs = true;
        _race(_two(4001, 4002), rookie, t);
        // mixed-kind eval (NN cache path, D5 nerves)
        _race(_four(4001, 4002, 1001, 4001), rookie, _eval(77, _eps(0, 5, 10, 3, 4)));
        // NN breeding (unit-granular, keccak rolls)
        _setKind(4003, 2, 13);
        _setKind(4004, 2, 14);
        _breed(4001, 4004, 4003, 0xBEEF01, 15, 40);
        _dumpNN(4003);
        _dumpDuel(4003); // duel rows: young-brain drop applies to NN kinds too
        _setKind(4005, 1, 15);
        _setKind(4006, 1, 16);
        _breed(4002, 4005, 4006, 99, 100, 100);
        _dumpNN(4006);
        // REALM track: world channels (ext plane) feed cols 28-35
        bytes memory t2 = hex"111111111111111111181010101010141111111111111111";
        bytes memory ext = new bytes(t2.length * 2);
        for (uint256 i; i < ext.length; i += 6) ext[i] = 0x01;
        for (uint256 i = 3; i < ext.length; i += 10) ext[i] = 0x07;
        uint256 realm = tm.addRealmTrack(8, 3, t2, ext);
        _logTrack(realm);
        for (uint32 r; r < 4; r++) _race(_one(4001), realm, _train(70 + r, 60, 6_250));
        _dumpNN(4001);
        _dumpAll(_two(4001, 4002));
        // measurement harness duels + resets
        for (uint32 k; k < 6; k++) {
            _duelOnce(4001, 4002, 900 + k, uint8(k % 2), k == 2, uint8(k == 3 ? 1 : 0), uint8(k == 4 ? 2 : 0), uint8(k == 5 ? 3 : 0), k == 1 ? 2 : 0, 0);
        }
        _dumpDuel(4001);
        _dumpDuel(4002);
        _reset(4002);
        _dumpNN(4002);
        _reset(4001);
        _dumpNN(4001);
    }

    /// 3. kind 3 (strafe-fire + JUMP) and kind 4 (DODGE): a kind-2 bud trained on
    /// plain W1 content, PROMOTEd, then W3 JUMP raising (mask 0x100) on the
    /// hurdle R0 + a hurdle ladder, W4 SHOOT raising (mask 0x0F0 + crate reward)
    /// on the crate R0 + a crate ladder, a full-TD kind-3 pass, eval races on
    /// both verb worlds, then PROMOTE3->4 and a deathmatch (ELIMINATION) duel.
    function test_parity_kind3() public {
        _open("kind3");
        uint256 plain = WorldBuilder._buildLadder(tm, 3, 0xB2);
        _logTrack(plain);
        uint256 hR0 = WorldBuilder._buildR0Hurdle(tm);
        _logTrack(hR0);
        uint256 hL = WorldBuilder._buildHurdleLadder(tm, 6, 0x71);
        _logTrack(hL);
        uint256 cR0 = WorldBuilder._buildR0Crate(tm);
        _logTrack(cR0);
        uint256 cL = WorldBuilder._buildCrateLadder(tm, 6, 0x7A);
        _logTrack(cL);
        _setKind(5001, 2, 21);
        for (uint32 r; r < 8; r++) _race(_one(5001), plain, _train(300 + r * 137, 60, 6_250));
        _promote(5001, 5002, 22, false);
        for (uint32 r; r < 10; r++) {
            QRaceEngine.RaceCfg memory c = _train(800 + r * 137, 60, 6_250);
            c.nnTrainMask = 0x100;
            c.nnExtInputs = true;
            _race(_one(5002), r % 2 == 0 ? hR0 : hL, c);
        }
        _dumpNN(5002);
        for (uint32 r; r < 10; r++) {
            QRaceEngine.RaceCfg memory c = _train(1800 + r * 137, 60, 6_250);
            c.nnTrainMask = 0x0F0;
            c.nnExtInputs = true;
            c.crateReward = 8;
            _race(_one(5002), r % 2 == 0 ? cR0 : cL, c);
        }
        _dumpNN(5002);
        for (uint32 r; r < 3; r++) {
            QRaceEngine.RaceCfg memory c = _train(2800 + r * 137, 30, 6_250);
            c.nnExtInputs = true;
            _race(_one(5002), cL, c);
        }
        _dumpNN(5002);
        QRaceEngine.RaceCfg memory e = _eval(1234, _eps(0, 0, 0, 0, 1));
        e.nnExtInputs = true;
        _race(_one(5002), hL, e);
        _race(_one(5002), cL, e);
        e.seed = 555; e.raceEps = _eps(8, 8, 0, 0, 2);
        _race(_two(5002, 5001), cL, e);
        // PROMOTE3->4 + deathmatch arena (crates as cover)
        _promote(5002, 5003, 23, true);
        string[] memory arena = new string[](7);
        arena[0] = "#########";
        arena[1] = "#S.....S#";
        arena[2] = "#..C.C..#";
        arena[3] = "#...F...#";
        arena[4] = "#..C.C..#";
        arena[5] = "#S.....S#";
        arena[6] = "#########";
        uint256 box = _ascii(arena);
        for (uint32 r; r < 6; r++) {
            QRaceEngine.RaceCfg memory d = _train(4100 + r * 137, 70, 6_250);
            d.nnExtInputs = true;
            d.dmHp = 3;
            d.hitReward = 8;
            d.hitPenalty = 4;
            d.nnTrainMask = r < 3 ? uint16(0x200) : uint16(0);
            d.dmStunNoHist = r == 5;
            d.maxTicks = 40;
            _race(_two(5003, 5002), box, d);
        }
        QRaceEngine.RaceCfg memory de = _eval(2024, _eps(10, 10, 0, 0, 2));
        de.nnExtInputs = true;
        de.dmHp = 2;
        _race(_two(5003, 5002), box, de);
        _dumpAll(_two(5002, 5003));
        _qrow(5002, 0x4040);
        _qrow(5002, 0x4404);
        _qrow(5003, 0x4040);
        _qrow(5001, 0x4444);
    }

    /// 4. P2/P3 tiles under TABULAR brains: contact-smash crates (0xF0 and the
    /// X-AFF nova 0xF1), a W4 crate wall, hurdles as bounce walls, crate
    /// reward individual + team, multi-car.
    function test_parity_crates_hurdles() public {
        _open("crates_hurdles");
        uint256 wall = WorldBuilder._buildCrateWall(tm, 5, 0x8E);
        _logTrack(wall);
        string[] memory rows = new string[](7);
        rows[0] = "#########";
        rows[1] = "#S.C.N..#";
        rows[2] = "#S#H#C#.#";
        rows[3] = "#..N..H.#";
        rows[4] = "#.#C#.#C#";
        rows[5] = "#..H.N.F#";
        rows[6] = "#########";
        uint256 mix = _ascii(rows);
        for (uint32 r; r < 12; r++) {
            QRaceEngine.RaceCfg memory c = _train(40 + r * 137, 80, 100_000);
            c.crateReward = r % 3 == 0 ? int16(0) : int16(6);
            c.crateRewardTeam = r % 3 == 2;
            _race(r % 2 == 0 ? _two(6001, 6002) : _one(6001), r % 2 == 0 ? mix : wall, c);
        }
        _race(_four(6001, 6002, 6003, 6001), mix, _eval(31, _eps(5, 5, 5, 5, 4)));
        _race(_two(6001, 6002), wall, _eval(32, _eps(0, 20, 0, 0, 2)));
        _dumpAll(_two(6001, 6002));
    }

    /// 5. W5 "Delivery" under its registered ModeSpec (ModeCfgLib.applyMode:
    /// carryEnabled, deliverReward 40 individual, EVENT_COUNT / EV_DELIVER,
    /// maxTicks 44) on all four W5 geometries, plus a TEAM-credit 2-car variant.
    function test_parity_w5_carry() public {
        _open("w5_carry");
        uint256 r0 = WorldBuilder._buildW5R0(tm);
        _logTrack(r0);
        uint256 r1 = WorldBuilder._buildW5R1(tm);
        _logTrack(r1);
        uint256 r2 = WorldBuilder._buildW5R2(tm);
        _logTrack(r2);
        uint256 trial = WorldBuilder._buildW5Trial(tm);
        _logTrack(trial);
        WorldRegistry.ModeSpec memory m;
        m.winCondition = 2;
        m.winEventClass = 3;
        m.carryEnabled = true;
        m.deliverReward = 40;
        uint256[3] memory rungs = [r0, r1, r2];
        for (uint32 r; r < 24; r++) {
            QRaceEngine.RaceCfg memory c = _train(9000 + r * 137, _petEps(r * 3), 100_000);
            c.maxTicks = 44;
            c = ModeCfgLib.applyMode(c, m);
            _race(_one(7001), rungs[r % 3], c);
        }
        QRaceEngine.RaceCfg memory e = _eval(4040, _eps(0, 0, 0, 0, 1));
        e.maxTicks = 44;
        e = ModeCfgLib.applyMode(e, m);
        _race(_one(7001), trial, e);
        m.deliverTeam = true;
        m.winEventTeam = true;
        for (uint32 r; r < 6; r++) {
            QRaceEngine.RaceCfg memory c = _train(9500 + r * 137, 50, 100_000);
            c.maxTicks = 44;
            c.opponentSense = true;
            c = ModeCfgLib.applyMode(c, m);
            _race(_two(7001, 7002), r % 2 == 0 ? r2 : trial, c);
        }
        _race(_two(7001, 7002), trial, ModeCfgLib.applyMode(_eval(4041, _eps(3, 3, 0, 0, 2)), m));
        _dumpAll(_two(7001, 7002));
        _w5PerCar(m, rungs, trial, r2);
    }

    /// 2026-09-30: PER-CAR ITEMS (ACTOR credit, 2-3 cars), WORK DONE, the
    /// pickup hindsight credit + the NN WORK / HOLD senses (a kind-2 courier
    /// trains and races; Tier A + Tier C on some races so the col-57 HOLD /
    /// Tier-C de-dup path runs), on the old rungs and a W5 lane ladder.
    function _w5PerCar(WorldRegistry.ModeSpec memory m, uint256[3] memory rungs, uint256 trial, uint256 r2) internal {
        uint256 lane = WorldBuilder._buildW5Lane(tm, 0x07050705, 5, 10);
        _logTrack(lane);
        rungs[1] = lane;
        m.deliverTeam = false;
        m.winEventTeam = false;
        _setKind(7003, 2, 77);
        for (uint32 r; r < 10; r++) {
            QRaceEngine.RaceCfg memory c = _train(9700 + r * 137, 40, 100_000);
            c.maxTicks = 44;
            c.nnExtInputs = r % 2 == 1;
            c.opponentSense = r % 3 == 2;
            c = ModeCfgLib.applyMode(c, m);
            _race(r % 2 == 0 ? _two(7003, 7001) : _one(7003), rungs[r % 3], c);
        }
        _w5Eval(m, trial, r2);
    }

    function _w5Eval(WorldRegistry.ModeSpec memory m, uint256 trial, uint256 r2) internal {
        uint256[] memory three = new uint256[](3);
        three[0] = 7001;
        three[1] = 7003;
        three[2] = 7002;
        QRaceEngine.RaceCfg memory e3 = _eval(4042, _eps(3, 3, 3, 0, 3));
        e3.maxTicks = 44;
        e3.nnExtInputs = true;
        _race(three, trial, ModeCfgLib.applyMode(e3, m));
        _race(_two(7003, 7002), r2, ModeCfgLib.applyMode(_eval(4043, _eps(4, 3, 0, 0, 2)), m));
        _dumpAll(three);
    }

    /// 6. L2 PLOT harvest (0xD0 state machine + ripen TIMER), EVENT_COUNT /
    /// EV_HARVEST scoring, individual + team credit, default and explicit
    /// ripenTicks, tabular and an NN kind-2 farmer.
    function test_parity_plot() public {
        _open("plot");
        string[] memory rows = new string[](8);
        rows[0] = "###########";
        rows[1] = "#...SFS...#";
        rows[2] = "##D#####D##";
        rows[3] = "##D#####D##";
        rows[4] = "##D#####D##";
        rows[5] = "##D#####D##";
        rows[6] = "##D#####D##";
        rows[7] = "###########";
        uint256 farm = _ascii(rows);
        _setKind(8003, 2, 31);
        for (uint32 r; r < 16; r++) {
            QRaceEngine.RaceCfg memory c = _train(200 + r * 137, 70, 100_000);
            c.maxTicks = 60;
            c.harvestReward = 25;
            c.harvestRewardTeam = r % 2 == 1;
            c.ripenTicks = r % 4 == 0 ? 0 : 2;
            c.winCond = 2;
            c.winEventClass = 2;
            c.winEventTeam = r % 2 == 1;
            if (r % 4 == 3) {
                c.alphaPpm = 6_250;
                _race(_two(8003, 8001), farm, c);
            } else {
                _race(_two(8001, 8002), farm, c);
            }
        }
        QRaceEngine.RaceCfg memory e = _eval(606, _eps(0, 0, 0, 0, 3));
        e.maxTicks = 60;
        e.ripenTicks = 2;
        e.winCond = 2;
        e.winEventClass = 2;
        _race(_four(8001, 8002, 8003, 8004), farm, e);
        // a plot track run as plain FINISH_ORDER racing (plots still tend/harvest)
        e.winCond = 0;
        e.ripenTicks = 1;
        _race(_two(8001, 8002), farm, e);
        _dumpAll(_two(8001, 8003));
    }

    /// 7. RAM (shove) + DRAFT (slipstream) resolution, with opponentSense on,
    /// on a contested goo corridor and an open arena, 2- and 4-car, ram-only,
    /// draft-only and both.
    function test_parity_ram_draft() public {
        _open("ram_draft");
        string[] memory cor = new string[](14);
        cor[0] = "###";
        cor[1] = "#S#";
        cor[2] = "#S#";
        cor[3] = "#.#";
        cor[4] = "#.#";
        cor[5] = "#g#";
        cor[6] = "#.#";
        cor[7] = "#.#";
        cor[8] = "#g#";
        cor[9] = "#.#";
        cor[10] = "#.#";
        cor[11] = "#g#";
        cor[12] = "#F#";
        cor[13] = "###";
        uint256 corridor = _ascii(cor);
        string[] memory ar = new string[](9);
        ar[0] = "#######";
        ar[1] = "#SSSS.#";
        ar[2] = "#.....#";
        ar[3] = "#..g..#";
        ar[4] = "#.....#";
        ar[5] = "#.g...#";
        ar[6] = "#...g.#";
        ar[7] = "#..F..#";
        ar[8] = "#######";
        uint256 arena = _ascii(ar);
        for (uint32 r; r < 18; r++) {
            QRaceEngine.RaceCfg memory c = _train(1300 + r * 137, 60, 100_000);
            c.opponentSense = true;
            c.ramEnabled = r % 3 != 1;
            c.draftEnabled = r % 3 != 0;
            c.duelGame = r % 2 == 0 ? 1 : 0;
            if (r % 2 == 0) _race(_two(9001, 9002), corridor, c);
            else _race(_four(9001, 9002, 9003, 9004), arena, c);
        }
        QRaceEngine.RaceCfg memory e = _eval(1777, _eps(4, 4, 4, 4, 4));
        e.opponentSense = true;
        e.ramEnabled = true;
        e.draftEnabled = true;
        _race(_four(9001, 9002, 9003, 9004), arena, e);
        _race(_two(9002, 9001), corridor, e);
        _setKind(9005, 2, 41);
        QRaceEngine.RaceCfg memory n = _train(1999, 50, 6_250);
        n.opponentSense = true;
        n.nnExtInputs = true;
        n.ramEnabled = true;
        n.draftEnabled = true;
        _race(_four(9005, 9001, 9002, 9003), arena, n);
        _dumpAll(_four(9001, 9002, 9003, 9005));
    }

    /// 8. Reserved tile classes 0x50..0xC0 (registerable, road-clamped inert
    /// until their rows ship) incl. the 0x90/0xA0 carry bytes on a NON-carry
    /// race, beside paint/boost/goo; tabular + NN (Tier A ext), then the same
    /// track with carryEnabled armed.
    function test_parity_reserved() public {
        _open("reserved");
        string[] memory rows = new string[](7);
        rows[0] = "#########";
        rows[1] = "#S.5.6.7#";
        rows[2] = "#.#####8#";
        rows[3] = "#p9.a.rb#";
        rows[4] = "#.#####c#";
        rows[5] = "#g.c.I.A#";
        rows[6] = "#######F#";
        uint256 res = _ascii(rows);
        _setKind(10002, 2, 51);
        for (uint32 r; r < 10; r++) {
            _race(_one(10001), res, _train(3100 + r * 137, 70, 100_000));
            QRaceEngine.RaceCfg memory c = _train(3200 + r * 137, 70, 6_250);
            c.nnExtInputs = true;
            _race(_one(10002), res, c);
        }
        _race(_two(10001, 10002), res, _eval(3300, _eps(2, 2, 0, 0, 2)));
        QRaceEngine.RaceCfg memory k = _train(3400, 50, 100_000);
        k.carryEnabled = true;
        k.deliverReward = 10;
        _race(_two(10001, 10002), res, k);
        _dumpAll(_two(10001, 10002));
    }
}

/// WORLD DAILY MAZE parity (dailies v2): the demo's JS port (demo/engine.js
/// ENGINE.worldMaze) of WorldMazeGen.generate + ClassMaze.analyze +
/// WorldDailyMaze.previewSeed, checked candidate-by-candidate by
/// test/demo-parity.js against test/parity/out/world-maze.wmaze.
contract WorldMazeParityTest is Test {
    function _spec(uint256 i) internal pure returns (DailyMazeSpec memory) {
        if (i == 0) return DailySpecs.movement();
        if (i == 1) return DailySpecs.venturi();
        if (i == 2) return DailySpecs.jumping();
        if (i == 3) return DailySpecs.shooting();
        if (i == 4) return DailySpecs.delivery();
        if (i == 5) return DailySpecs.farm();
        if (i == 6) return DailySpecs.movementFamily();
        if (i == 7) return DailySpecs.venturiFamily();
        if (i == 8) return DailySpecs.jumpingFamily();
        if (i == 9) return DailySpecs.shootingFamily();
        if (i == 10) return DailySpecs.deliveryFamily();
        return DailySpecs.farmFamily();
    }

    function test_parity_world_maze() public {
        string memory p = "test/parity/out/world-maze.wmaze";
        vm.writeFile(p, "");
        for (uint256 i; i < 12; i++) {
            DailyMazeSpec memory s = _spec(i);
            for (uint32 d = 20_700; d < (i < 6 ? 20_704 : 20_740); d++) {
                for (uint256 a; a < 3; a++) {
                    uint8 space = uint8(1 + (a & 1));
                    uint32 wid = uint32(i + 1 + a * 7);
                    uint32 seed = uint32(uint256(keccak256(abi.encodePacked("maze-runners-world-daily", space, wid, d, a))));
                    uint8 fam = DailyMazeLib.familyOf(s);
                    (bytes memory t, uint8 w, uint8 h, bool ok) =
                        fam != 0 ? WorldFamilyGen.generate(fam, seed) : WorldMazeGen.generate(s, seed);
                    (bool solv, uint256 al) = ClassMaze.analyze(t, w, h);
                    vm.writeLine(
                        p,
                        string.concat(
                            "{\"preset\":", vm.toString(i), ",\"space\":", vm.toString(space), ",\"world\":", vm.toString(wid),
                            ",\"day\":", vm.toString(d), ",\"attempt\":", vm.toString(a), ",\"seed\":", vm.toString(seed),
                            ",\"ok\":", ok ? "true" : "false", ",\"solvable\":", solv ? "true" : "false", ",\"alias\":",
                            vm.toString(al), ",\"w\":", vm.toString(w), ",\"h\":", vm.toString(h), ",\"tiles\":\"",
                            vm.toString(t), "\"}"
                        )
                    );
                }
            }
        }
    }

    /// The daily ghost wager's SETTLE-TIME draw (WorldDailyMaze.draw, owner
    /// ruling 2026-10-04): per preset, 12 keys -> (ok, w, h, tiles), checked
    /// by test/demo-parity.js against demo/engine.js worldMaze.draw.
    function test_parity_wager_draw() public {
        string memory p = "test/parity/out/wager-draw.wmaze";
        vm.writeFile(p, "");
        TrackManager tm = new TrackManager();
        WorldDailyMaze dm = new WorldDailyMaze(tm);
        tm.setAuthor(address(dm), true);
        dm.setRoller(address(this), true);
        for (uint256 i; i < 12; i++) {
            DailyMazeSpec memory s = _spec(i);
            for (uint256 j; j < 12; j++) {
                bytes32 k = keccak256(abi.encodePacked("wager-draw-parity", i, j));
                (bool ok, uint256 id) = dm.draw(s, k);
                bytes memory t;
                uint8 w;
                uint8 h;
                if (ok) (w, h,, t,,) = tm.getTrack(id);
                vm.writeLine(
                    p,
                    string.concat(
                        "{\"preset\":", vm.toString(i), ",\"key\":\"", vm.toString(k), "\",\"ok\":", ok ? "true" : "false",
                        ",\"w\":", vm.toString(w), ",\"h\":", vm.toString(h), ",\"tiles\":\"", vm.toString(t), "\"}"
                    )
                );
            }
        }
    }
}
