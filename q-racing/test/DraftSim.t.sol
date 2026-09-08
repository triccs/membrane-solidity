// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// DRAFT SIM — DRAFT/SLIPSTREAM verb adoption measurement (research/verb-frontier.md,
// the last Tier-1 verb from the committed frontier, 2026-09-06 "adopt all we can").
//
// The verb: a MOVE-MODIFIER (v1) — a car that MOVES while TUCKED behind a live
// rival (a rival occupies the cell exactly `speed` cells ahead on its heading, THE
// SAME cell the D12 opponentSense flag-5 overlay lights) advances ONE extra cell
// along its heading iff that cell is free; else the move is unchanged. Unlike RAM's
// forward-shove (which pushes the rival further ahead and can never overtake), the
// slipstream ends one cell PAST the rival's pocket — it CAN overtake a stalled or
// slower leader. Mode-gated (RaceCfg.draftEnabled, default OFF = byte-exact legacy).
// SENSE reuses the existing flag-5 route nibble (ZERO new sense channels); no new
// action column; no reward event (the tempo edge is paid by finish-order).
//
// ARMS (8 rotating seeds each):
//   M-DRF1  does it FIRE?  certified movers on a narrow contested (sticky) 1-wide
//           corridor, DRAFT on -> count slipstreams/race (getLastRaceDrafts) under
//           HIGH exploration. Plus the appearance check: draft-OFF-trained pets vs
//           draft-ON-trained pets, both draft-on -> do off-trained pets draft?
//   M-DRF2  does it create DEPTH? the SAME two pets, DRAFT off vs on, same seeds ->
//           win-split / finish-time / slipstream delta (a controlled A/B: the only
//           variable is the modifier). On a 1-wide corridor a leader can only be
//           passed via the slipstream, so the follower's win rate is the signal.
//   M-DRF3  REGRESSION: single car on a plain corridor -> replayHash(draft off) ==
//           replayHash(draft on) exactly (inert without a pocket); a walled two-car
//           no-contact race asserted the same. (Full default suite = byte-exact by
//           construction: draftEnabled defaults false, no existing test sets it.)
//
// GATE for adoption: slipstreams occur, >=1 arm shows a measurable depth delta,
// zero regression when off. BENCH is an acceptable verdict (the dodge precedent).
//
// Run:  FOUNDRY_PROFILE=sims forge test --match-contract DraftSim -vv

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";

contract DraftSim is Test {
    TrackManager tm;
    QRaceEngine engine;

    uint256 constant A = 72_001;      // baseline mover 0 (draft-OFF trained)
    uint256 constant B = 72_002;      // baseline mover 1 (draft-OFF trained)
    uint256 constant DA = 72_003;     // draft-trained mover
    uint256 constant DB = 72_004;     // draft-trained sparring partner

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
    /// tiles (0x12 = road + F_STICKY) that make the leader skip a turn — so it goes
    /// STATIONARY and the follower behind it can SLIPSTREAM past (draft fires, and
    /// on a 1-wide track this is the ONLY way to overtake). Same track shape RAM
    /// used, since a stalled leader is exactly the ram/draft opportunity.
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
    /// cars can NEVER share a column, so no rival is ever in the other's heading
    /// pocket — a guaranteed no-draft 2-car byte-exact reference (the pass runs but
    /// can never fire).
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

    // ---- training (kind-2 movement NN, standard recipe, RAM's shape) ----------

    /// Train a PAIR of kind-2 movers together on `trk` (both learn, so each is a
    /// competent mover in the presence of an opponent). opponentSense on = the
    /// enemy-ahead sense that DRAFT keys off is live during training.
    function _trainPair(uint256 c0, uint256 c1, uint256 trk, uint32 seedBase, uint32 n, bool draft)
        external
    {
        uint256[] memory ids = new uint256[](2);
        ids[0] = c0; ids[1] = c1;
        for (uint32 s; s < n; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            uint256 drop = uint256(s) * 8 / 10;
            cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop); // GRR cooling 90 -> 15
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.seed = seedBase + s * 137;
            cfg.alphaPpm = 6_250;
            cfg.nnExtInputs = true;
            cfg.opponentSense = true;
            cfg.draftEnabled = draft;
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
        uint32 drafts0;    // slipstreams taken by car 0
        uint32 drafts1;
        uint32 draftRaces; // races with >=1 slipstream
    }

    /// Run EVALS races of (id0, id1) on `trk`, draft on/off, opponentSense on.
    /// Small per-car nerves give tie-break variety; determinism is seeded so
    /// draft-on vs draft-off with the same seeds isolates the modifier.
    function _eval(uint256 id0, uint256 id1, uint256 trk, bool draft, uint32 seedBase, uint8 eps)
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
            cfg.draftEnabled = draft;
            engine.runRace(address(this), ids, trk, cfg);
            (,,,,, , bytes memory rankIdx, uint16[] memory steps, bytes memory fin) =
                engine.getLastRace(address(this));
            if (uint8(rankIdx[0]) == 0) a.wins0++; else a.wins1++;
            if (uint8(fin[0]) == 1) { a.fin0++; a.steps0 += steps[0]; } else a.steps0 += TICKS;
            if (uint8(fin[1]) == 1) { a.fin1++; a.steps1 += steps[1]; } else a.steps1 += TICKS;
            if (draft) {
                uint16[] memory dr = engine.getLastRaceDrafts(address(this));
                uint32 tot;
                if (dr.length == 2) { a.drafts0 += dr[0]; a.drafts1 += dr[1]; tot = uint32(dr[0]) + dr[1]; }
                if (tot > 0) a.draftRaces++;
            }
        }
    }

    function _logAgg(string memory tag, Agg memory a) internal view {
        console2.log(string.concat(
            "  ", tag,
            " win0/1=", vm.toString(a.wins0), "/", vm.toString(a.wins1),
            " fin0/1=", vm.toString(a.fin0), "/", vm.toString(a.fin1),
            " meanSteps0/1=", vm.toString(a.steps0 / EVALS), "/", vm.toString(a.steps1 / EVALS),
            " drafts0/1=", vm.toString(a.drafts0), "/", vm.toString(a.drafts1),
            " draftRaces=", vm.toString(a.draftRaces), "/", vm.toString(EVALS)
        ));
    }

    // ==========================================================================
    //  THE MEASUREMENT
    // ==========================================================================

    function test_draft_measure() public {
        uint256 corr = this._corridor(16, true);   // contested sticky corridor
        uint256 plain = this._plain(16);            // single-car byte-exact ref
        uint256 twoL = this._twoLane(10);           // no-contact 2-car ref

        // --- raise baseline movers A,B together (draft OFF, opp ON) ---
        engine.setBrainKind(A, 2, 0xA10);
        engine.setBrainKind(B, 2, 0xB20);
        this._trainPair(A, B, corr, 40_000, 500, false);
        // --- raise a DRAFT-trained pair DA,DB (draft ON, opp ON) ---
        engine.setBrainKind(DA, 2, 0xC30);
        engine.setBrainKind(DB, 2, 0xD40);
        this._trainPair(DA, DB, corr, 41_000, 500, true);

        console2.log("=== M-DRF1: does the DRAFT MODIFIER FIRE? ===");
        // (a) mechanic probe: movers under HIGH exploration (eps 70) tuck behind a
        // goo-stalled rival by chance -> the slipstream must fire (proves the +1
        // advance works independent of what a policy chooses).
        Agg memory mech = this._eval(A, B, corr, true, 0x9000, 70);
        _logAgg("mechanic eps70", mech);
        assertGt(mech.drafts0 + mech.drafts1, 0, "M-DRF1: DRAFT modifier never fired under contact");
        // (b) appearance check, greedy pets (eps 4): DRAFT is a PASSIVE modifier
        // (fires whenever tucked, not a chosen action) — so unlike RAM/CARRY an
        // off-trained pet may still draft. Report honestly.
        Agg memory offTrainedNat = this._eval(A, B, corr, true, 0x9100, 4);   // draft-OFF-trained
        Agg memory onTrainedNat  = this._eval(DA, DB, corr, true, 0x9100, 4); // draft-ON-trained
        _logAgg("nat draft-off-trained", offTrainedNat);
        _logAgg("nat draft-on-trained ", onTrainedNat);

        console2.log("=== M-DRF2: depth? SAME (draft-trained) pets, DRAFT off vs on, same seeds ===");
        Agg memory d_off = this._eval(DA, DB, corr, false, 0x9300, 4);
        Agg memory d_on  = this._eval(DA, DB, corr, true,  0x9300, 4); // identical seeds
        _logAgg("DRAFT-off", d_off);
        _logAgg("DRAFT-on ", d_on);
        int256 dWin0 = int256(uint256(d_on.wins0)) - int256(uint256(d_off.wins0));
        int256 dSteps0 = int256(uint256(d_on.steps0 / EVALS)) - int256(uint256(d_off.steps0 / EVALS));
        int256 dSteps1 = int256(uint256(d_on.steps1 / EVALS)) - int256(uint256(d_off.steps1 / EVALS));
        console2.log(string.concat(
            "  DEPTH delta (on-off): dWin0=", vm.toString(dWin0),
            " dMeanSteps0=", vm.toString(dSteps0),
            " dMeanSteps1=", vm.toString(dSteps1),
            " slipstreams(on)=", vm.toString(d_on.drafts0 + d_on.drafts1)
        ));

        // --- M-DRF1b learning: draft-trained DA vs draft-naive B, both draft-on ---
        console2.log("=== M-DRF1b: draft-trained vs draft-naive (both draft-on) ===");
        Agg memory learn = this._eval(DA, B, corr, true, 0x9200, 4);
        _logAgg("DAtrained-vs-Bnaive", learn);
        console2.log(string.concat(
            "  draft-trained win rate = ", vm.toString(learn.wins0), "/", vm.toString(EVALS),
            "  (trained slipstreams=", vm.toString(learn.drafts0),
            " naive slipstreams=", vm.toString(learn.drafts1), ")"
        ));

        // --- M-DRF3 regression: byte-exact when off / no pocket ---
        console2.log("=== M-DRF3: regression (byte-exact) ===");
        bytes32 h1off = this._hashRace(A, plain, false, 0x7001, false);
        bytes32 h1on  = this._hashRace(A, plain, true,  0x7001, false);
        console2.log(string.concat("  single-car plain: off=", vm.toString(h1off), " on=", vm.toString(h1on)));
        assertEq(h1on, h1off, "M-DRF3: single-car replay hash moved with DRAFT on");

        bytes32 h2off = this._hashRace(A, twoL, false, 0x7002, true);   // 2 cars, own lanes
        bytes32 h2on  = this._hashRace(A, twoL, true,  0x7002, true);
        console2.log(string.concat("  two-lane no-contact: off=", vm.toString(h2off), " on=", vm.toString(h2on)));
        assertEq(h2on, h2off, "M-DRF3: no-contact 2-car replay hash moved with DRAFT on");
    }

    /// Run one race and return its replayHash. `two` = also field car B (index 1).
    function _hashRace(uint256 id0, uint256 trk, bool draft, uint32 seed, bool two)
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
        cfg.draftEnabled = draft;
        engine.runRace(address(this), ids, trk, cfg);
        (,,,,, bytes32 replayHash,,,) = engine.getLastRace(address(this));
        h = replayHash;
    }
}
