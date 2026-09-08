// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// RAM SIM — RAM/SHOVE verb adoption measurement (research/verb-frontier.md, the
// first owner-greenlit Tier-1 verb, 2026-09-06 "adopt all we can, RAM first").
//
// The verb: a RESOLUTION RULE on MOVE (v1) — a car that moves into a cell held
// by a STATIONARY live rival SHOVES it one cell along the mover's heading iff the
// cell behind is free; else the move just stops. Mode-gated (RaceCfg.ramEnabled,
// default OFF = byte-exact legacy). Enemy-ahead SENSE reuses the existing D12
// opponentSense flag-5 route nibble (ZERO new sense channels).
//
// ARMS (8 rotating seeds each):
//   M-RAM1  does it FIRE?  certified movers on a narrow contested (sticky) 1-wide
//           corridor, RAM on -> count shoves/race (getLastRaceRams). Plus a
//           learning probe: a RAM-trained pet vs a RAM-naive pet, both ram-on.
//   M-RAM2  does it create DEPTH? the SAME two pets, RAM off vs RAM on, same
//           seeds -> win-split / finish-time / shove delta (a controlled A/B: the
//           only variable is the rule).
//   M-RAM3  REGRESSION: single car on a plain corridor -> replayHash(ram off) ==
//           replayHash(ram on) exactly (the pass is inert without contact); a
//           two-car spaced race asserted the same. (Full default suite = byte-
//           exact by construction: ramEnabled defaults false, no existing test
//           sets it.)
//
// GATE for adoption: rams occur, >=1 arm shows a measurable skill/depth delta,
// zero regression when off.
//
// Run:  FOUNDRY_PROFILE=sims forge test --match-contract RamSim -vv

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";

contract RamSim is Test {
    TrackManager tm;
    QRaceEngine engine;

    uint256 constant A = 71_001;      // baseline mover 0
    uint256 constant B = 71_002;      // baseline mover 1
    uint256 constant RA = 71_003;     // ram-trained mover
    uint256 constant RB = 71_004;     // ram-trained sparring partner

    uint16 constant TICKS = 48;
    uint32 constant EVALS = 8;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
    }

    // ---- track painters (external self-calls relieve the via_ir stack) --------

    function _blank(uint8 w, uint8 h) internal pure returns (bytes memory t) {
        t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) t[i] = bytes1(uint8(0x01)); // wall
    }

    function _set(bytes memory t, uint256 w, uint256 x, uint256 y, uint8 b) internal pure {
        t[y * w + x] = bytes1(b);
    }

    /// NARROW CONTESTED 1-wide vertical corridor. Two starts STACKED at the top
    /// (single file forced), a finish row at the bottom. `sticky` scatters goo
    /// tiles (0x12 = road + F_STICKY) that make the leader skip a turn — so the
    /// follower moves into a STATIONARY rival and the RAM rule fires naturally.
    function _corridor(uint8 h, bool sticky) external returns (uint256 id) {
        uint8 w = 3; // interior width 1 (x=1)
        bytes memory t = _blank(w, h);
        for (uint256 y = 1; y + 1 < h; y++) _set(t, w, 1, y, 0x10); // road
        _set(t, w, 1, 1, 0x18); // start (car spawns here)
        _set(t, w, 1, 2, 0x18); // start (second car, right behind)
        if (sticky) {
            for (uint256 y = 5; y + 2 < h; y += 3) _set(t, w, 1, y, 0x12); // goo
        }
        _set(t, w, 1, h - 2, 0x14); // finish
        id = tm.addTrack(w, h, t);
    }

    /// PLAIN 1-wide corridor, ONE start (single-car byte-exact reference).
    function _plain(uint8 h) external returns (uint256 id) {
        uint8 w = 3;
        bytes memory t = _blank(w, h);
        for (uint256 y = 1; y + 1 < h; y++) _set(t, w, 1, y, 0x10);
        _set(t, w, 1, 1, 0x18);
        _set(t, w, 1, h - 2, 0x14);
        id = tm.addTrack(w, h, t);
    }

    /// TWO WALLED-OFF 1-wide lanes (x=1 and x=3, x=2 a solid wall column). The two
    /// cars can NEVER share a cell by construction — a guaranteed no-contact 2-car
    /// byte-exact reference for the RAM pass (the pass runs but can never shove).
    function _twoLane(uint8 h) external returns (uint256 id) {
        uint8 w = 5; // interior x=1 (lane 0), x=2 wall, x=3 (lane 1)
        bytes memory t = _blank(w, h);
        for (uint256 y = 1; y + 1 < h; y++) { _set(t, w, 1, y, 0x10); _set(t, w, 3, y, 0x10); }
        _set(t, w, 1, 1, 0x18);
        _set(t, w, 3, 1, 0x18);
        _set(t, w, 1, h - 2, 0x14);
        _set(t, w, 3, h - 2, 0x14);
        id = tm.addTrack(w, h, t);
    }

    // ---- training (kind-2 movement NN, standard recipe) -----------------------

    /// Train a PAIR of kind-2 movers together on `trk` (both learn, so each is a
    /// competent mover in the presence of an opponent). opponentSense on = the
    /// enemy-ahead sense that RAM keys off is live during training.
    function _trainPair(uint256 c0, uint256 c1, uint256 trk, uint32 seedBase, uint32 n, bool ram)
        external
    {
        uint256[] memory ids = new uint256[](2);
        ids[0] = c0; ids[1] = c1;
        for (uint32 s; s < n; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            uint256 drop = uint256(s) * 8 / 10;
            cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.seed = seedBase + s * 137;
            cfg.alphaPpm = 6_250;
            cfg.nnExtInputs = true;
            cfg.opponentSense = true;
            cfg.ramEnabled = ram;
            cfg.maxTicks = TICKS;
            engine.runRace(address(this), ids, trk, cfg);
        }
    }

    // ---- eval ------------------------------------------------------------------

    struct Agg {
        uint32 wins0;      // races car index 0 finished first
        uint32 wins1;
        uint32 fin0;       // races car 0 reached the finish
        uint32 fin1;
        uint32 steps0;     // sum of car-0 steps (TICKS if unfinished)
        uint32 steps1;
        uint32 rams0;      // shoves dealt by car 0
        uint32 rams1;
        uint32 ramRaces;   // races with >=1 shove
    }

    /// Run EVALS races of (id0, id1) on `trk`, ram on/off, opponentSense on.
    /// Small per-car nerves (4%) give tie-break variety; determinism is seeded so
    /// ram-on vs ram-off with the same seeds isolates the rule.
    function _eval(uint256 id0, uint256 id1, uint256 trk, bool ram, uint32 seedBase, uint8 eps)
        external
        returns (Agg memory a)
    {
        uint256[] memory ids = new uint256[](2);
        ids[0] = id0; ids[1] = id1;
        for (uint32 e; e < EVALS; e++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](2);
            cfg.raceEps[0] = eps; cfg.raceEps[1] = eps;
            cfg.seed = seedBase + e * 7919;
            cfg.maxTicks = TICKS;
            cfg.nnExtInputs = true;
            cfg.opponentSense = true;
            cfg.ramEnabled = ram;
            engine.runRace(address(this), ids, trk, cfg);
            (,,,,, , bytes memory rankIdx, uint16[] memory steps, bytes memory fin) =
                engine.getLastRace(address(this));
            if (uint8(rankIdx[0]) == 0) a.wins0++; else a.wins1++;
            if (uint8(fin[0]) == 1) { a.fin0++; a.steps0 += steps[0]; } else a.steps0 += TICKS;
            if (uint8(fin[1]) == 1) { a.fin1++; a.steps1 += steps[1]; } else a.steps1 += TICKS;
            if (ram) {
                uint16[] memory rr = engine.getLastRaceRams(address(this));
                uint32 tot;
                if (rr.length == 2) { a.rams0 += rr[0]; a.rams1 += rr[1]; tot = uint32(rr[0]) + rr[1]; }
                if (tot > 0) a.ramRaces++;
            }
        }
    }

    function _clone(uint256 from, uint256 into, uint32 seed) internal {
        (, uint256[] memory w) = engine.getNNBrain(from);
        engine.setBrainKind(into, 2, seed);
        engine.setNNBrainWeights(into, w);
    }

    function _logAgg(string memory tag, Agg memory a) internal view {
        console2.log(string.concat(
            "  ", tag,
            " win0/1=", vm.toString(a.wins0), "/", vm.toString(a.wins1),
            " fin0/1=", vm.toString(a.fin0), "/", vm.toString(a.fin1),
            " meanSteps0/1=", vm.toString(a.steps0 / EVALS), "/", vm.toString(a.steps1 / EVALS),
            " rams0/1=", vm.toString(a.rams0), "/", vm.toString(a.rams1),
            " ramRaces=", vm.toString(a.ramRaces), "/", vm.toString(EVALS)
        ));
    }

    // ==========================================================================
    //  THE MEASUREMENT
    // ==========================================================================

    function test_ram_measure() public {
        uint256 corr = this._corridor(16, true);   // contested sticky corridor
        uint256 plain = this._plain(16);            // single-car byte-exact ref
        uint256 twoL = this._twoLane(10);           // no-contact 2-car ref

        // --- raise baseline movers A,B together (ram OFF, opp ON) ---
        engine.setBrainKind(A, 2, 0xA10);
        engine.setBrainKind(B, 2, 0xB20);
        this._trainPair(A, B, corr, 40_000, 500, false);
        // --- raise a RAM-trained pair RA,RB (ram ON, opp ON) ---
        engine.setBrainKind(RA, 2, 0xC30);
        engine.setBrainKind(RB, 2, 0xD40);
        this._trainPair(RA, RB, corr, 41_000, 500, true);

        console2.log("=== M-RAM1: does the RAM RULE FIRE? ===");
        // (a) mechanic probe: baseline movers under HIGH exploration (eps 70) DO
        // move into occupied cells by chance -> the rule must fire (proves the
        // shove works independent of what a policy chooses).
        Agg memory mech = this._eval(A, B, corr, true, 0x9000, 70);
        _logAgg("mechanic eps70", mech);
        assertGt(mech.rams0 + mech.rams1, 0, "M-RAM1: RAM rule never fired under contact");
        // (b) natural occurrence, greedy pets (eps 4):
        Agg memory offTrainedNat = this._eval(A, B, corr, true, 0x9100, 4);   // ram-OFF-trained
        Agg memory onTrainedNat  = this._eval(RA, RB, corr, true, 0x9100, 4); // ram-ON-trained
        _logAgg("nat ram-off-trained", offTrainedNat);
        _logAgg("nat ram-on-trained ", onTrainedNat);

        console2.log("=== M-RAM2: depth? SAME (ram-trained) pets, RAM off vs on, same seeds ===");
        Agg memory d_off = this._eval(RA, RB, corr, false, 0x9300, 4);
        Agg memory d_on  = this._eval(RA, RB, corr, true,  0x9300, 4); // identical seeds
        _logAgg("RAM-off", d_off);
        _logAgg("RAM-on ", d_on);
        int256 dWin0 = int256(uint256(d_on.wins0)) - int256(uint256(d_off.wins0));
        int256 dSteps0 = int256(uint256(d_on.steps0 / EVALS)) - int256(uint256(d_off.steps0 / EVALS));
        int256 dSteps1 = int256(uint256(d_on.steps1 / EVALS)) - int256(uint256(d_off.steps1 / EVALS));
        console2.log(string.concat(
            "  DEPTH delta (on-off): dWin0=", vm.toString(dWin0),
            " dMeanSteps0=", vm.toString(dSteps0),
            " dMeanSteps1=", vm.toString(dSteps1),
            " shoves(on)=", vm.toString(d_on.rams0 + d_on.rams1)
        ));

        // --- M-RAM1b learning: ram-trained RA vs ram-naive B, both ram-on ---
        console2.log("=== M-RAM1b: ram-trained vs ram-naive (both ram-on) ===");
        Agg memory learn = this._eval(RA, B, corr, true, 0x9200, 4);
        _logAgg("RAtrained-vs-Bnaive", learn);
        console2.log(string.concat(
            "  ram-trained win rate = ", vm.toString(learn.wins0), "/", vm.toString(EVALS),
            "  (trained shoves=", vm.toString(learn.rams0),
            " naive shoves=", vm.toString(learn.rams1), ")"
        ));

        // --- M-RAM3 regression: byte-exact when off / no contact ---
        console2.log("=== M-RAM3: regression (byte-exact) ===");
        bytes32 h1off = this._hashRace(A, plain, false, 0x7001, false);
        bytes32 h1on  = this._hashRace(A, plain, true,  0x7001, false);
        console2.log(string.concat("  single-car plain: off=", vm.toString(h1off), " on=", vm.toString(h1on)));
        assertEq(h1on, h1off, "M-RAM3: single-car replay hash moved with RAM on");

        bytes32 h2off = this._hashRace(A, twoL, false, 0x7002, true);   // 2 cars, own lanes
        bytes32 h2on  = this._hashRace(A, twoL, true,  0x7002, true);
        console2.log(string.concat("  two-lane no-contact: off=", vm.toString(h2off), " on=", vm.toString(h2on)));
        assertEq(h2on, h2off, "M-RAM3: no-contact 2-car replay hash moved with RAM on");
    }

    /// Run one race and return its replayHash. `two` = also field car B (index 1).
    function _hashRace(uint256 id0, uint256 trk, bool ram, uint32 seed, bool two)
        external
        returns (bytes32 h)
    {
        uint256[] memory ids = new uint256[](two ? 2 : 1);
        ids[0] = id0;
        if (two) ids[1] = B;
        QRaceEngine.RaceCfg memory cfg;
        cfg.raceEps = new uint8[](two ? 2 : 1);
        cfg.seed = seed;
        cfg.maxTicks = TICKS;
        cfg.nnExtInputs = true;
        cfg.opponentSense = true;
        cfg.ramEnabled = ram;
        engine.runRace(address(this), ids, trk, cfg);
        (,,,,, bytes32 replayHash,,,) = engine.getLastRace(address(this));
        h = replayHash;
    }
}
