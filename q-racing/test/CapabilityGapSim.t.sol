// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// CAPABILITY GAP SIMULATION — research harness, not a regression test.
//
// Gate #3 of the NN-first promotion (research/neural-brain-v1.md): a track
// whose optimal play REQUIRES a sense tabular brains cannot afford.
//
// THE TRACK ("speed ladder"): 4 identical-geometry junctions. At each, two
// parallel 7-cell corridors rejoin; one is paved speed-2, the other speed-1.
// BOTH speeds sit below DEFAULT_BOOST_SPEED=3, so both corridors read
// flag Normal(4) — to a tabular brain every junction hashes to ONE aliased
// state and the best possible policy is a fixed turn (2 of 4 junctions
// fast, since the fast side alternates L,R,R,L). Tier A tile-speed columns
// (cfg.nnExtInputs) bucket speed 1 vs 2 apart, so an NN brain observes
// which side is fast at each junction and can take all 4.
//   perfect-play steps ~= 25-26; all-slow ~= 38; tabular-best ~= 31-32.
// Equal cell-length corridors mean BFS progress is IDENTICAL on both sides
// — the reward cannot leak the answer; only perception + discounting can.
//
// METRIC: best-ever greedy steps observed across chunked training probes
// (churn finding #6 means P(good at fixed N) undersells capability; the
// per-chunk probe IS the product's probe-and-freeze loop, so best-ever is
// exactly what a frozen brain would keep).
//
// Run in parallel, one process each:
//   FOUNDRY_PROFILE=sims forge test --match-test test_gate3_tabular -vv
//   FOUNDRY_PROFILE=sims forge test --match-test test_gate3_mlpExt -vv

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";

contract CapabilityGapSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256 track;

    uint8 constant SEEDS = 12;
    uint16 constant CAP = 2000;
    uint16 constant CHUNK = 40;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
        track = _buildSpeedLadder();
    }

    // ---- the speed-ladder track -------------------------------------------

    function _set(bytes memory t, uint256 w, uint256 x, uint256 y, uint8 b) internal pure {
        t[y * w + x] = bytes1(b);
    }

    function _buildSpeedLadder() internal returns (uint256 id) {
        uint8 w = 7;
        uint8 h = 32;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x01)); // wall everywhere, carve below
        }
        _set(t, w, 3, 1, 0x18); // start (bit3) + speed nibble 1

        // fast side per junction: L, R, R, L (balanced — a fixed tabular
        // turn gets exactly 2 of 4)
        uint8[4] memory fastLeft = [uint8(1), 0, 0, 1];
        for (uint256 j; j < 4; j++) {
            uint256 R = 2 + j * 7;
            _set(t, w, 3, R, 0x10); // junction cell, speed 1
            (uint256 fx, uint256 sx) = fastLeft[j] == 1 ? (uint256(2), uint256(4)) : (uint256(4), uint256(2));
            for (uint256 r = R; r <= R + 5; r++) {
                _set(t, w, fx, r, 0x20); // fast corridor: speed 2 (still Normal!)
                _set(t, w, sx, r, 0x10); // slow corridor: speed 1
            }
            // last corridor row unpaved so speed-2 cars decelerate before
            // the turn (no overshoot into the far corridor)
            _set(t, w, 2, R + 6, 0x10);
            _set(t, w, 4, R + 6, 0x10);
            _set(t, w, 3, R + 6, 0x10); // rejoin
        }
        _set(t, w, 3, 30, 0x14); // finish (bit2) + speed 1
        id = tm.addTrack(w, h, t);
    }

    // ---- v3: the signpost ladder (realm world-channel discriminator) -------
    // The speed ladder FAILED as a discriminator (v2 measured): own-speed
    // leaks to tabular through D9's speed-scaled lookahead (a speed-2 car
    // samples different geometry) and through destination-only wall checks
    // (speed-2 cars jump 1-cell walls). Any speed texture is entangled with
    // dynamics. The only physics-inert sense is the realm EXT PLANE — so v3
    // marks the correct turn purely informationally:
    //   all tiles speed-1; at each junction the wrong side is a +2-tick
    //   detour jog with IDENTICAL first two cells; the correct entry carries
    //   world-channel-0 byte 0x01. Junction/entry/interior observations are
    //   flag-aliased across junctions; correct side alternates L,R,R,L.
    //   perfect ~37 steps; fixed-turn tabular ~41 (2 detours). Gap = 4.0.
    // Doubles as the realms learnability demo (research/neural-brain-v1.md
    // open item): can a brain learn an author's channel semantics?

    function _buildSignpostLadder() internal returns (uint256 id) {
        uint8 w = 7;
        uint8 h = 32;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        bytes memory plane = new bytes(uint256(w) * uint256(h) * 2);
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x01));
        }
        _set(t, w, 3, 1, 0x18); // start
        uint8[4] memory corrLeft = [uint8(1), 0, 0, 1];
        for (uint256 j; j < 4; j++) {
            uint256 R = 2 + j * 7;
            _set(t, w, 3, R, 0x10); // junction
            (uint256 cx, uint256 wx) = corrLeft[j] == 1 ? (uint256(2), uint256(4)) : (uint256(4), uint256(2));
            uint256 ox = wx == 2 ? 1 : 5; // outer jog column for the wrong side
            for (uint256 r = R; r <= R + 6; r++) {
                _set(t, w, cx, r, 0x10); // correct: straight 7-cell corridor
            }
            for (uint256 r = R; r <= R + 2; r++) {
                _set(t, w, wx, r, 0x10); // wrong: same first cells...
            }
            for (uint256 r = R + 2; r <= R + 6; r++) {
                _set(t, w, ox, r, 0x10); // ...then a detour jog outside
            }
            _set(t, w, wx, R + 6, 0x10); // jog re-entry
            _set(t, w, 3, R + 6, 0x10); // rejoin
            plane[(R * w + cx) * 2] = 0x01; // the signpost: channel 0 on the correct entry
        }
        _set(t, w, 3, 30, 0x14); // finish
        id = tm.addRealmTrack(w, h, t, plane);
    }

    function test_gate3v3_tabular() public {
        track = _buildSignpostLadder();
        _runGate3(0, 72_000, "G3vTAB");
    }

    function test_gate3v3_mlp() public {
        track = _buildSignpostLadder();
        _runGate3(2, 73_000, "G3vNN");
    }

    // ---- v4: dead-end signposts --------------------------------------------
    // v3 MEASURED: the +2-tick detour differential is BELOW the learnable
    // floor of int8 TD (both kinds sat at the identical 350 fixed-turn
    // ceiling; the NN never used the channel). v4 raises the stakes past any
    // quantization floor: the wrong side is a DEAD END whose aliased
    // interior livelocks a committed policy to DNF. A fixed-turn brain
    // cannot finish; only reading the channel finishes. The channel paints
    // the WHOLE correct corridor (authoring choice: more exposures/race).

    function _buildDeadendLadder() internal returns (uint256 id) {
        uint8 w = 7;
        uint8 h = 32;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        bytes memory plane = new bytes(uint256(w) * uint256(h) * 2);
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x01));
        }
        _set(t, w, 3, 1, 0x18);
        uint8[4] memory corrLeft = [uint8(1), 0, 0, 1];
        for (uint256 j; j < 4; j++) {
            uint256 R = 2 + j * 7;
            _set(t, w, 3, R, 0x10);
            (uint256 cx, uint256 wx) = corrLeft[j] == 1 ? (uint256(2), uint256(4)) : (uint256(4), uint256(2));
            for (uint256 r = R; r <= R + 6; r++) {
                _set(t, w, cx, r, 0x10); // correct corridor
                plane[(r * w + cx) * 2] = 0x01; // channel 0 along its length
            }
            for (uint256 r = R; r <= R + 2; r++) {
                _set(t, w, wx, r, 0x10); // wrong: 3 cells, then wall (dead end)
            }
            _set(t, w, 3, R + 6, 0x10); // rejoin
        }
        _set(t, w, 3, 30, 0x14);
        id = tm.addRealmTrack(w, h, t, plane);
    }

    function test_gate3v4_tabular() public {
        track = _buildDeadendLadder();
        _runGate3(0, 74_000, "G4TAB");
    }

    function test_gate3v4_mlp() public {
        track = _buildDeadendLadder();
        _runGate3(2, 75_000, "G4NN");
    }

    // ---- v6: sticky signposts (inside the learnability window) -------------
    // v4 MEASURED 0/12 for BOTH kinds: dead-ends made reward too sparse to
    // learn from at all. Finding #8 revised: the window is two-sided —
    // differential > int8 floor (v3 under) AND dense/completable reward
    // (v4 over). v6: wrong corridor rows R+2..R+5 are STICKY (+1 stuck tick
    // each, ~+4/wrong junction), first interior row stays Normal so entries
    // remain flag-aliased at the junction (sticky is invisible until one
    // cell deep). Channel 0 still paints the correct corridor. Races always
    // complete. Expected: NN (channels) ~perfect; tabular fixed-turn +8ish.

    function _buildStickyLadder() internal returns (uint256 id) {
        uint8 w = 7;
        uint8 h = 32;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        bytes memory plane = new bytes(uint256(w) * uint256(h) * 2);
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x01));
        }
        _set(t, w, 3, 1, 0x18);
        uint8[4] memory corrLeft = [uint8(1), 0, 0, 1];
        for (uint256 j; j < 4; j++) {
            uint256 R = 2 + j * 7;
            _set(t, w, 3, R, 0x10);
            (uint256 cx, uint256 wx) = corrLeft[j] == 1 ? (uint256(2), uint256(4)) : (uint256(4), uint256(2));
            for (uint256 r = R; r <= R + 6; r++) {
                _set(t, w, cx, r, 0x10); // correct corridor
                plane[(r * w + cx) * 2] = 0x01; // channel 0 marks it
            }
            _set(t, w, wx, R, 0x10); // wrong entry: Normal (aliased)
            _set(t, w, wx, R + 1, 0x10); // first interior: Normal (sticky hidden)
            for (uint256 r = R + 2; r <= R + 5; r++) {
                _set(t, w, wx, r, 0x12); // sticky (bit1) + speed 1
            }
            _set(t, w, wx, R + 6, 0x10);
            _set(t, w, 3, R + 6, 0x10); // rejoin
        }
        _set(t, w, 3, 30, 0x14);
        id = tm.addRealmTrack(w, h, t, plane);
    }

    function test_gate3v6_tabular() public {
        track = _buildStickyLadder();
        _runGate3(0, 78_000, "G6TAB");
    }

    function test_gate3v6_mlp() public {
        track = _buildStickyLadder();
        _runGate3(2, 79_000, "G6NN");
    }

    // ---- v5: generalization at scale (owner hypothesis 2026-09-03) ---------
    // "On a larger speed track the NN would win — random should only compete
    // on smaller tracks." Mechanism: tabular's small-track weapons scale
    // badly (tie-break lottery dies as (1/2)^junctions; leak-signature
    // memorization explodes against the 2401-state cap when geometry
    // varies), while the NN's one shared rule — turn toward the higher
    // Tier A speed bucket — costs the same 1236 params at any scale.
    // 8 junctions, VARIED odd strides [7,5,9,5,7,9,5,7] (odd keeps speed-2
    // landing parity on the turn row), fast side balanced [L,R,R,L,R,L,L,R].
    // Slow line ~72 ticks (under the 100-tick cap); NN-perfect ~47.

    function _buildVariedSpeedLadder() internal returns (uint256 id) {
        uint8 w = 7;
        uint8 h = 58;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x01));
        }
        _set(t, w, 3, 1, 0x18); // start
        uint8[8] memory strides = [uint8(7), 5, 9, 5, 7, 9, 5, 7];
        uint8[8] memory fastLeft = [uint8(1), 0, 0, 1, 0, 1, 1, 0];
        uint256 R = 2;
        for (uint256 j; j < 8; j++) {
            uint256 S = strides[j];
            _set(t, w, 3, R, 0x10); // junction
            (uint256 fx, uint256 sx) = fastLeft[j] == 1 ? (uint256(2), uint256(4)) : (uint256(4), uint256(2));
            for (uint256 r = R; r <= R + S - 2; r++) {
                _set(t, w, fx, r, 0x20); // fast: speed 2 (sub-boost, reads Normal)
                _set(t, w, sx, r, 0x10); // slow: speed 1
            }
            _set(t, w, 2, R + S - 1, 0x10); // turn row unpaved (no overshoot)
            _set(t, w, 4, R + S - 1, 0x10);
            _set(t, w, 3, R + S - 1, 0x10); // rejoin
            R += S;
        }
        _set(t, w, 3, R, 0x14); // finish
        id = tm.addTrack(w, h, t);
    }

    function test_gate3v5_tabular() public {
        track = _buildVariedSpeedLadder();
        _runGate3(0, 76_000, "G5TAB");
    }

    function test_gate3v5_mlp() public {
        track = _buildVariedSpeedLadder();
        _runGate3(2, 77_000, "G5NN");
    }

    // ---- signposts at the CALM kernel (Q8.8 + alpha 6250) ------------------
    // Raw Q8.8 flooded these with variance noise; the calm kernel is what
    // the 256x-finer floor was FOR. Does channel-reading appear now?
    function test_gate3v3_mlp_a6250() public {
        track = _buildSignpostLadder();
        _runGate3A(72_500, "V3A");
    }

    function test_gate3v6_mlp_a6250() public {
        track = _buildStickyLadder();
        _runGate3A(73_500, "V6A");
    }

    function _runGate3A(uint256 idBase, string memory tag) internal {
        uint32 sumBest;
        uint8 finishers;
        for (uint8 s = 0; s < SEEDS; s++) {
            uint32 base = 11_000 + uint32(s) * 7919;
            uint256 id = idBase + s;
            engine.setBrainKind(id, 2, base);
            uint32 best = 1000;
            uint16 bestAt;
            for (uint16 c = 0; c < CAP / CHUNK; c++) {
                this.trainChunkA(id, base, uint32(c) * CHUNK, CHUNK, 6_250);
                uint32 m = this.greedyMeanX10(id, true);
                if (m < best) {
                    best = m;
                    bestAt = (c + 1) * CHUNK;
                }
            }
            if (best < 1000) {
                sumBest += best;
                finishers++;
            }
            console2.log(string.concat(tag, " seed=", vm.toString(s)));
            console2.log("  bestMeanX10/atRace", best, bestAt);
        }
        console2.log(string.concat(tag, " SUMMARY finishers/12"), finishers);
        if (finishers > 0) {
            console2.log("  avg bestMeanX10", sumBest / finishers);
        }
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    // ---- Q8.8 + lowered alpha (finding #11 iteration) ----------------------
    //   FOUNDRY_PROFILE=sims forge test --match-test test_gate3v5_mlp_a6250 -vv
    function test_gate3v5_mlp_a6250() public {
        track = _buildVariedSpeedLadder();
        uint32 sumBest;
        uint8 finishers;
        for (uint8 s = 0; s < SEEDS; s++) {
            uint32 base = 11_000 + uint32(s) * 7919;
            uint256 id = 81_000 + s;
            engine.setBrainKind(id, 2, base);
            uint32 best = 1000;
            uint16 bestAt;
            for (uint16 c = 0; c < CAP / CHUNK; c++) {
                this.trainChunkA(id, base, uint32(c) * CHUNK, CHUNK, 6_250);
                uint32 m = this.greedyMeanX10(id, true);
                if (m < best) {
                    best = m;
                    bestAt = (c + 1) * CHUNK;
                }
            }
            if (best < 1000) {
                sumBest += best;
                finishers++;
            }
            console2.log("G5A seed=", s);
            console2.log("  bestMeanX10/atRace", best, bestAt);
        }
        console2.log("G5A SUMMARY finishers/12", finishers);
        if (finishers > 0) {
            console2.log("  avg bestMeanX10", sumBest / finishers);
        }
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    function trainChunkA(uint256 id, uint32 seedBase, uint32 s0, uint32 n, uint32 alpha) external {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 s = s0; s < s0 + n; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            uint256 drop = uint256(s) * 8 / 10;
            cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.seed = seedBase + s * 137;
            cfg.alphaPpm = alpha;
            cfg.nnExtInputs = true;
            engine.runRace(address(this), ids, track, cfg);
        }
    }

    // ---- training / probing ------------------------------------------------

    function trainChunk(uint256 id, uint32 seedBase, uint32 s0, uint32 n, bool ext) external {
        uint32 alpha = engine.brainKind(id) == 0 ? 100_000 : 12_500;
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 s = s0; s < s0 + n; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            uint256 drop = uint256(s) * 8 / 10;
            cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.seed = seedBase + s * 137;
            cfg.alphaPpm = alpha;
            cfg.nnExtInputs = ext;
            engine.runRace(address(this), ids, track, cfg);
        }
    }

    /// MEAN greedy steps x10 over 8 fixed-seed solo races (DNF = 100).
    /// v2 metric: the v1 min-over-3 probe was defeated by the tie-break
    /// lottery — an aliased tabular brain with Q[L]==Q[R] turns RANDOMLY at
    /// each junction (seeded bestTie), so min-over-many-probes eventually
    /// samples the 1-in-16 all-fast race and reads as "perception" (measured:
    /// 12/12 tabular at 24-25 best). A perception policy is all-fast EVERY
    /// race (mean ~250); the lottery policy averages 2 fast (mean ~310).
    function greedyMeanX10(uint256 id, bool ext) external returns (uint32 mx10) {
        uint32 total;
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 r = 0; r < 8; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](1); // eps 0 = pure greedy
            cfg.seed = 70_000 + r * 977;
            cfg.nnExtInputs = ext;
            (, bool fin, uint16 steps) = engine.runRace(address(this), ids, track, cfg);
            total += fin ? steps : 100;
        }
        mx10 = total * 10 / 8;
    }

    // ---- pools -------------------------------------------------------------

    function test_gate3_tabular() public {
        _runGate3(0, 70_000, "G3TAB");
    }

    function test_gate3_mlpExt() public {
        _runGate3(2, 71_000, "G3NN");
    }

    function _runGate3(uint8 kind, uint256 idBase, string memory tag) internal {
        bool ext = kind == 2;
        uint32 sumBest;
        uint8 finishers;
        for (uint8 s = 0; s < SEEDS; s++) {
            uint32 base = 11_000 + uint32(s) * 7919;
            uint256 id = idBase + s;
            if (kind != 0) engine.setBrainKind(id, kind, base);
            uint32 best = 1000;
            uint16 bestAt;
            for (uint16 c = 0; c < CAP / CHUNK; c++) {
                this.trainChunk(id, base, uint32(c) * CHUNK, CHUNK, ext);
                uint32 m = this.greedyMeanX10(id, ext);
                if (m < best) {
                    best = m;
                    bestAt = (c + 1) * CHUNK;
                }
            }
            if (best < 1000) {
                sumBest += best;
                finishers++;
            }
            console2.log(string.concat(tag, " seed=", vm.toString(s)));
            console2.log("  bestMeanX10/atRace", best, bestAt);
        }
        console2.log(string.concat(tag, " SUMMARY finishers/12"), finishers);
        if (finishers > 0) {
            console2.log("  avg bestMeanX10", sumBest / finishers);
        }
        assertGt(uint256(finishers), 0, "apparatus: nobody finished");
    }
}
