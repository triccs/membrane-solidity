// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TrackManager} from "../src/TrackManager.sol";
import {WorldCampaign} from "../src/WorldCampaign.sol";
import {WorldRegistry, MS_WIN_EVENT_COUNT} from "../src/WorldRegistry.sol";
import {TrackData} from "./TrackData.sol";
import {WorldFamilyGen} from "../src/WorldFamilyGen.sol";
import {FlowTracks} from "./FlowTracks.sol";

/// @title WorldBuilder — shared track-generation + world-registration core
/// @notice Turns the measured curriculum research (movement-curriculum.md
///         M0-M4, research/neural-brain-v1.md findings #21/#24/#25) into
///         on-chain world data for WorldCampaign. Used by both
///         script/RegisterWorlds.s.sol (the deploy artifact) and
///         test/RegisterWorlds.t.sol (its regression test) so the exact
///         same build+register logic runs in both places.
///
///         _buildLadder/_paint are byte-for-byte ports of
///         test/ProductRaceSim.t.sol's helpers (also duplicated verbatim in
///         test/CurriculumM4Sim.t.sol) — identical keccak("track", salt)
///         derivation, so every ladder built here is track-identical to the
///         one the research measured. _buildVenturi is the same byte-for-
///         byte port of test/CurriculumM4Sim.t.sol's helper (keccak(
///         "venturi", salt)). Do not "clean up" these functions independent
///         of their test-file originals — a divergence would silently
///         de-sync the shipped tracks from the measured research.
///
/// @dev This is a LIBRARY, not a contract: every function below is
///      `internal`, so calls are inlined into the caller's own bytecode
///      rather than dispatched via CALL/DELEGATECALL. That means
///      `tm.addTrack(...)` and `wc.registerWorld(...)` execute with the
///      CALLER's msg.sender preserved — whether the caller is
///      RegisterWorlds.run() (broadcaster = the TrackManager/WorldCampaign
///      owner) or the test contract itself (owner, since it deployed both
///      fresh in setUp). No ownership-transfer plumbing needed either way.
library WorldBuilder {
    /// Legacy mean-bar field for the POOLED Trial worlds (W1/W2): the world is
    /// registered with a nonzero legacy bar (registerWorldFull requires one),
    /// but once setTrialPool arms the pool, certification is per race against
    /// each draw's optimal time (W*_TRIAL_MULT_BPS / W*_TRIAL_NEED) and this
    /// value is unused.
    uint32 internal constant W1_TRIAL_BAR_X10 = 700;

    // ---- the probe-gated curriculum (research/campaign-trials.md §3-§4, MEASURED
    // on the byte-exact engine twin, 3 starter lines x 60 held-out seeds) ------
    // W1 rung lessons (FlowTracks draws, chosen by a held-out search over draws:
    // train seeds 0-11, validated 100-139, reported on 300-359):
    uint256 internal constant W1_J1_SEED = 27;
    uint256 internal constant W1_TURNS_SEED = 16;
    uint256 internal constant W1_J3_SEED = 25;
    uint256 internal constant W1_GOO_SEED = 9;
    uint256 internal constant PROBE_SEED0 = 100; // probe pools: distinct family draws from seed 100
    uint256 internal constant PROBE_POOL = 8;
    uint256 internal constant TRIAL_SEED0 = 1000; // Trial pools: distinct draws from seed 1000
    uint256 internal constant TRIAL_POOL = 16;
    uint16 internal constant W1_TRIAL_MULT_BPS = 13_000; // per race <= ceil(1.3 x optimal)
    uint8 internal constant W1_TRIAL_NEED = 7; // of 8
    uint16 internal constant W2_TRIAL_MULT_BPS = 13_000;
    uint8 internal constant W2_TRIAL_NEED = 6; // 2026-10-02: 6 of 8 (calibration: 7 of 8 certified 77%, 6 of 8 89% with 0.3% control attempts)
    // W2 SPEED lessons (2026-10-02, research/campaign-trials.md §16): KIND_SBOOST /
    // KIND_SSLICK draws picked by the calibration lesson search (boost first).
    uint256 internal constant W2_SLICK_SEED = 15;
    uint256 internal constant W2_BOOST_SEED = 18;

    /// The measured gate (same for every gated world): 6 probe races on the
    /// rung's pool at greedy nerves, each within 1.5x the draw's optimal time,
    /// 8 review races over the graduated rungs' pools, rehearse 1 in 4, NN
    /// alpha halved after the first graduation (14 races max per probe; the
    /// 6/8 split beat 8/6 on the exact on-chain protocol, 180 seeds per line:
    /// fresh-probe retention 93-94% vs 90-93%).
    function gate() internal pure returns (WorldCampaign.Gate memory g) {
        g.probeRaces = 6;
        g.reviewRaces = 8;
        g.probeEps = 0;
        g.rehearseEvery = 4;
        g.probeMultBps = 15_000;
        g.alphaAfterPpm = 3_125;
    }

    /// Verb worlds (kind-3 buds): a kind-3 race costs ~125k gas a tick (the
    /// 9-head forward pass runs every tick, no row cache, legality scans), so
    /// the probe is 4 current + 4 review races on SHORT draws (MEASURED on
    /// chain, research/campaign-trials.md §6).
    function verbGate() internal pure returns (WorldCampaign.Gate memory g) {
        g = gate();
        g.probeRaces = 4;
        g.reviewRaces = 4;
    }

    struct BuildResult {
        uint256[4] w1Rungs; // J1 (built, NOT a rung since 2026-10-02), TURNS, J3, GOO flow lessons (FlowTracks)
        uint256 w1TrialDraws; // pooled W1 Trial size (FlowTracks KIND_TRIAL)
        uint256 venturiA; // venturi salt 0x0A — W2 rung 0
        uint256 venturiE; // venturi salt 0x0E — W2 rung 1
        uint256 venturi2D; // venturi salt 0x2D — W2 rung 2 (finding #25 "W2D")
        uint256 w2TrialDraws; // pooled W2 Trial size (FlowTracks KIND_STRIAL draws no rung has)
        uint256[2] w2Rungs; // 2026-10-02 W2 SPEED rungs: BOOST (boost lanes) then SLICK (fast vs goo) lessons
        uint32 world1Id; // "Movement" — rootable, default Trial protocol
        uint32 world2Id; // "Venturi" (the SPEED world since 2026-10-02) — not rootable; venturiA/E/2D stay BUILT, no longer registered
        // ---- World 3 "Jumping" (rootable=false) — the JUMP verb world -------
        // Content is research/w4-jumping-world.md's curriculum: the memo
        // naming predates the 2026-09-05 campaign-order ruling (movement worlds
        // first, JUMPING 3rd, SHOOTING 4th), so "w4" is this THIRD world.
        // Every track is a byte-identical port of test/JumpSim.t.sol's measured
        // funded recipe (test_jump_funded) — same keccak("track", salt) strides
        // and full-hurdle-row geometry, so registered tracks match the measured.
        uint256 jumpR0; // R0 single-hurdle corridor (port of JumpSim._buildR0)
        uint256[2] w3Lessons; // FlowTracks HJUNC / HJOG lessons (2026-10-02 v2: down jumps, then EAST jumps)
        uint256 w3TrialDraws; // pooled W3 Trial size (KIND_HTRIAL)
        uint32 world3Id; // "Jumping" — not rootable, PROMOTES to kind 3, JUMP head only (0x100)
        // ---- World 4 "Shooting" (rootable=false) — the SHOOT verb world -----
        uint256 crateR0; // R0 single-crate corridor (port of _buildR0Crate)
        uint256[2] w4Lessons; // FlowTracks CJUNC / CJOG lessons (2026-10-02 v2: down shots, then EAST shots)
        uint256 w4TrialDraws; // pooled W4 Trial size (KIND_CTRIAL)
        uint32 world4Id; // "Shooting" — not rootable, PROMOTES to kind 3, strafe-fire heads only (0x0F0)
        // ---- World 5 "Delivery" (rootable=false) — the CARRY verb world ------
        // Content is research/verb-frontier.md's CARRY verb (owner-greenlit
        // 2026-09-06) as measured by test/CarrySim.t.sol: contact pickup on an
        // ITEM tile (0x90) with empty hands, contact drop + EV_DELIVER on a
        // DEPOSIT tile (0xA0) while holding. TABULAR-only in v1 (the holding
        // bit is the first internal-state sense; NN carry is deferred).
        // R0 "porter corridor" is a byte-for-byte port of the R0 idiom
        // (JumpSim._buildR0/ShootingSim._buildR0Crate): single item -> single
        // deposit, straight corridor, no fork. R1 "shuttle" is a byte-for-byte
        // port of CarrySim's M-CAR1 (the measured 24/24 perfect loop). R2
        // "fork" is NEW geometry (not measured by CarrySim): two single-row
        // fork/merge segments — an item fork then a deposit fork — so the
        // efficient line is gated on carry state (empty -> item branch,
        // holding -> deposit branch); either branch is always passable, a
        // wrong choice only forfeits that segment's delivery-reward
        // opportunity, never a dead end. Trial = "delivery run", FRESH
        // geometry (never a rung) combining a fork-gated item, a second
        // on-line item (no fork), and a fork-gated deposit.
        uint256 w5R0; // porter corridor (single item + single deposit)
        uint256 w5R1; // shuttle (CarrySim M-CAR1 port)
        uint256 w5R2; // fork (item fork then deposit fork)
        uint256 w5Trial; // delivery run — Trial, never a rung
        uint32 world5Id; // "Delivery" — not rootable; rungs R0 + w5Lane[0..3], Trial = lane ladder (2026-09-30, dailies-difficulty.md §5.2), bar 14 (NN #32 grind)
        uint256[4] w5Lane; // 2026-09-30 NN curriculum: the four lane-ladder rungs
        uint256 w5TrialV0; // the pre-2026-09-30 "delivery run" Trial (built, no longer registered)
    }

    // ------------------------------------------------------- track builders
    // Verbatim ports — see the file header for why these must stay identical
    // to their test/ProductRaceSim.t.sol / test/CurriculumM4Sim.t.sol originals.

    function _set(bytes memory t, uint256 w, uint256 x, uint256 y, uint8 b) internal pure {
        t[y * w + x] = bytes1(b);
    }

    /// Varied speed ladder with keccak-derived per-track strides and
    /// fast-side pattern. Port of ProductRaceSim.t.sol/_buildLadder.
    function _buildLadder(TrackManager tm, uint8 nJ, uint8 salt) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("track", salt)));
        uint8[] memory strides = new uint8[](nJ);
        uint256 hSum = 4;
        for (uint256 j; j < nJ; j++) {
            uint8[3] memory opts = [uint8(5), 7, 9]; // odd = speed-2 parity
            strides[j] = opts[(rnd >> (j * 4)) % 3];
            hSum += strides[j];
        }
        id = _paint(tm, strides, uint8(hSum), rnd);
    }

    /// Port of ProductRaceSim.t.sol/_paint.
    function _paint(TrackManager tm, uint8[] memory strides, uint8 h, uint256 rnd)
        internal
        returns (uint256 id)
    {
        uint8 w = 7;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x01));
        }
        _set(t, w, 3, 1, 0x18);
        uint256 R = 2;
        for (uint256 j; j < strides.length; j++) {
            uint256 S = strides[j];
            _set(t, w, 3, R, 0x10);
            bool fastLeft = (rnd >> (100 + j)) & 1 == 1;
            (uint256 fx, uint256 sx) = fastLeft ? (uint256(2), uint256(4)) : (uint256(4), uint256(2));
            for (uint256 r = R; r <= R + S - 2; r++) {
                _set(t, w, fx, r, 0x20);
                _set(t, w, sx, r, 0x10);
            }
            _set(t, w, 2, R + S - 1, 0x10);
            _set(t, w, 4, R + S - 1, 0x10);
            _set(t, w, 3, R + S - 1, 0x10);
            R += S;
        }
        _set(t, w, 3, R, 0x14);
        id = tm.addTrack(w, h, t);
    }

    /// LEAD-IN LADDER (2026-09-28, research/inverted-ghost.md §11 — the W1
    /// Trial luck-proofing, MEASURED by test/W1TrialGrindSim.t.sol). The
    /// _buildLadder(nJ, salt) ladder (same keccak("track", salt) strides and
    /// fast sides), shifted right, whose start is moved to the WEST end of an
    /// `L`-cell horizontal corridor on row 1 that drops into the ladder's top:
    ///   row 1:  # g S . . . . #      (g = goo behind the start, S = start)
    ///   row 2:  # # # # # # . #      (the drop = the old start cell)
    ///   row 3+: the ladder, centre column L + 1
    /// Every cell of the lead-in is a state the W1 ROOKIE / venturi rungs teach
    /// (walls above+below, road left+right -> RIGHT; the start sees goo behind
    /// it) and NO ladder contains, so a single-rung ladder memorizer meets two
    /// unseen tabular states before the ladder even starts; the drop and the
    /// ladder are byte-for-byte ladder states.
    function buildLeadLadder(TrackManager tm, uint8 nJ, uint8 salt, uint8 L) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("track", salt)));
        (uint8[] memory strides, uint256 hSum) = _leadStrides(nJ, rnd);
        uint256 w = uint256(L) + 5; // centre column L + 1, 3 columns to its right
        bytes memory t = new bytes(w * hSum);
        for (uint256 i; i < t.length; i++) t[i] = bytes1(uint8(0x01));
        _set(t, w, 1, 1, 0x12);
        _set(t, w, 2, 1, 0x18);
        for (uint256 x = 3; x <= uint256(L) + 1; x++) _set(t, w, x, 1, 0x10);
        _set(t, w, uint256(L) + 1, 2, 0x10);
        _paintLeadBody(t, w, uint256(L) + 1, strides, rnd);
        id = tm.addTrack(uint8(w), uint8(hSum), t);
    }

    function _leadStrides(uint8 nJ, uint256 rnd) private pure returns (uint8[] memory strides, uint256 hSum) {
        strides = new uint8[](nJ);
        hSum = 5;
        for (uint256 j; j < nJ; j++) {
            strides[j] = uint8(5 + 2 * ((rnd >> (j * 4)) % 3));
            hSum += strides[j];
        }
    }

    /// The _paint ladder body from row 3, centre column c; finish below it.
    function _paintLeadBody(bytes memory t, uint256 w, uint256 c, uint8[] memory strides, uint256 rnd) private pure {
        uint256 R = 3;
        for (uint256 j; j < strides.length; j++) {
            uint256 S = strides[j];
            _set(t, w, c, R, 0x10);
            (uint256 fx, uint256 sx) = (rnd >> (100 + j)) & 1 == 1 ? (c - 1, c + 1) : (c + 1, c - 1);
            for (uint256 y = R; y <= R + S - 2; y++) {
                _set(t, w, fx, y, 0x20);
                _set(t, w, sx, y, 0x10);
            }
            _set(t, w, c - 1, R + S - 1, 0x10);
            _set(t, w, c + 1, R + S - 1, 0x10);
            _set(t, w, c, R + S - 1, 0x10);
            R += S;
        }
        _set(t, w, c, R, 0x14);
    }

    /// Salt-varied venturi ring (line-spread family). Port of
    /// CurriculumM4Sim.t.sol/_buildVenturi.
    function _buildVenturi(TrackManager tm, uint8 salt) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("venturi", salt)));
        uint8 W = 13;
        uint8 H = 13;
        bytes memory t = new bytes(uint256(W) * uint256(H));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x11)); // all wall
        }
        // outer ring corridor: rows 1 & 11 (x 1..11), cols 1 & 11 (y 1..11)
        for (uint256 x = 1; x <= 11; x++) {
            _set(t, W, x, 1, 0x10);
            _set(t, W, x, 11, 0x10);
        }
        for (uint256 y = 1; y <= 11; y++) {
            _set(t, W, 1, y, 0x10);
            _set(t, W, 11, y, 0x10);
        }
        // central block x3..9, y2..10 stays wall (forces the north/south fork)
        // west inner goo lane (x=2, rows 2..10): 2-wide textured west corridor
        for (uint256 y = 2; y <= 10; y++) {
            _set(t, W, 2, y, 0x12);
        }
        // east inner goo descent on ONE half (keccak-picked): the textured side
        bool gooTop = (rnd & 1) == 1;
        if (gooTop) {
            for (uint256 y = 2; y <= 5; y++) {
                _set(t, W, 10, y, 0x12);
            }
        } else {
            for (uint256 y = 7; y <= 10; y++) {
                _set(t, W, 10, y, 0x12);
            }
        }
        // start on west outer lane (row 5/6/7), finish on east outer lane row 6
        uint256 sy = 5 + (rnd >> 1) % 3;
        _set(t, W, 1, sy, 0x18);
        _set(t, W, 11, 6, 0x14);
        id = tm.addTrack(W, H, t);
    }

    /// VENTURI BY ROWS (2026-09-29, research/campaign-trials.md §W2): the
    /// _buildVenturi ring with the east inner-lane goo given EXPLICITLY — bit k
    /// of `gooMask` paints (10, 2 + k), k = 0..8 — and the start row `sy` on the
    /// west outer lane; finish (11, 6) as always. _buildVenturi draws only
    /// goo-top (mask 0x00F) or goo-bottom (0x1E0) x start row 5/6/7, so its
    /// salts collide (0x0A == 0x0B == 0x0C byte-for-byte); this builder is the
    /// W2 Trial's source of layouts no rung draws.
    function buildVenturiRows(TrackManager tm, uint16 gooMask, uint8 sy) internal returns (uint256 id) {
        id = tm.addTrack(13, 13, venturiTiles(gooMask, sy));
    }

    function venturiTiles(uint16 gooMask, uint8 sy) internal pure returns (bytes memory t) {
        uint8 W = 13;
        t = new bytes(169);
        for (uint256 i; i < 169; i++) t[i] = bytes1(uint8(0x11));
        for (uint256 x = 1; x <= 11; x++) {
            _set(t, W, x, 1, 0x10);
            _set(t, W, x, 11, 0x10);
        }
        for (uint256 y = 1; y <= 11; y++) {
            _set(t, W, 1, y, 0x10);
            _set(t, W, 11, y, 0x10);
        }
        for (uint256 y = 2; y <= 10; y++) _set(t, W, 2, y, 0x12);
        for (uint256 k; k < 9; k++) if ((gooMask >> k) & 1 == 1) _set(t, W, 10, 2 + k, 0x12);
        _set(t, W, 1, sy, 0x18);
        _set(t, W, 11, 6, 0x14);
    }

    /// W2 venturi-family POOL (research/campaign-trials.md §2): draw s is the
    /// layout mask = r % 512, start row 5 + (r >> 9) % 3 with
    /// r = keccak256("w2venturi", uint256 s); keeps distinct tiles none of which
    /// is excluded. Returns the ids and the running exclusion list (so the
    /// Trial pool can also exclude the probe pool).
    function venturiPool(TrackManager tm, uint256 seed0, uint256 n, bytes32[] memory exclude)
        internal
        returns (uint256[] memory ids, bytes32[] memory seen)
    {
        ids = new uint256[](n);
        seen = new bytes32[](exclude.length + n);
        for (uint256 i; i < exclude.length; i++) seen[i] = exclude[i];
        uint256 m = exclude.length;
        uint256 got;
        for (uint256 s = seed0; got < n; s++) {
            uint256 r = uint256(keccak256(abi.encodePacked("w2venturi", s)));
            bytes memory t = venturiTiles(uint16(r % 512), uint8(5 + (r >> 9) % 3));
            bytes32 hsh = keccak256(abi.encodePacked(uint8(13), uint8(13), t));
            bool dup;
            for (uint256 i; i < m && !dup; i++) dup = seen[i] == hsh;
            if (dup) continue;
            seen[m++] = hsh;
            ids[got++] = tm.addTrack(13, 13, t);
        }
    }

    // ---------------------------------------------- verb-world track builders
    // Byte-for-byte ports of test/JumpSim.t.sol / test/ShootingSim.t.sol. The
    // sims call their painters `this._paint*(...)` (an external self-call) only
    // to shed a via_ir stack slot once the autopsy helpers had grown those test
    // contracts; here the painters are plain library `internal` functions —
    // each compiles in isolation, so the stack pressure the sims hit does not
    // apply. Strides use the de-arrayed form 5 + 2*sel (== {5,7,9}[sel]), the
    // exact arithmetic the sims settled on; keccak("track", salt) is preserved
    // so every ladder is track-identical to the measured recipe.

    /// R0 single-hurdle corridor — port of JumpSim._buildR0. One full hurdle
    /// row (0xE0) two cells from the start; jump is unavoidable.
    function _buildR0Hurdle(TrackManager tm) internal returns (uint256 id) {
        uint8 w = 7;
        uint8 h = 8;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x01));
        }
        _set(t, w, 3, 1, 0x18);
        _set(t, w, 3, 2, 0x10);
        _set(t, w, 2, 3, 0xE0);
        _set(t, w, 3, 3, 0xE0);
        _set(t, w, 4, 3, 0xE0);
        _set(t, w, 3, 4, 0x10);
        _set(t, w, 3, 5, 0x10);
        _set(t, w, 3, 6, 0x14);
        id = tm.addTrack(w, h, t);
    }

    /// R0 single-crate corridor — port of ShootingSim._buildR0Crate. One crate
    /// (0xF0) dead ahead at range 2.
    function _buildR0Crate(TrackManager tm) internal returns (uint256 id) {
        uint8 w = 7;
        uint8 h = 8;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x01));
        }
        _set(t, w, 3, 1, 0x18);
        _set(t, w, 3, 2, 0x10);
        _set(t, w, 3, 3, 0xF0);
        _set(t, w, 3, 4, 0x10);
        _set(t, w, 3, 5, 0x10);
        _set(t, w, 3, 6, 0x14);
        id = tm.addTrack(w, h, t);
    }

    /// Hurdle ladder (the H-family) — port of JumpSim._buildLadder(nJ, salt,
    /// true) + _paint(hurdles=true): a full 3-lane hurdle row (0xE0) at each
    /// stride midpoint, crossable ONLY by a 2-cell jump.
    function _buildHurdleLadder(TrackManager tm, uint8 nJ, uint8 salt) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("track", salt)));
        uint8[] memory strides = new uint8[](nJ);
        uint256 hSum = 4;
        for (uint256 j; j < nJ; j++) {
            strides[j] = uint8(5 + 2 * ((rnd >> (j * 4)) % 3));
            hSum += strides[j];
        }
        id = _paintHurdle(tm, strides, uint8(hSum), rnd);
    }

    function _paintHurdle(TrackManager tm, uint8[] memory strides, uint8 h, uint256 rnd)
        internal
        returns (uint256 id)
    {
        uint8 w = 7;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x01));
        }
        _set(t, w, 3, 1, 0x18);
        uint256 R = 2;
        for (uint256 j; j < strides.length; j++) {
            uint256 S = strides[j];
            _set(t, w, 3, R, 0x10);
            bool fastLeft = (rnd >> (100 + j)) & 1 == 1;
            (uint256 fx, uint256 sx) = fastLeft ? (uint256(2), uint256(4)) : (uint256(4), uint256(2));
            for (uint256 r = R; r <= R + S - 2; r++) {
                _set(t, w, fx, r, 0x20);
                _set(t, w, sx, r, 0x10);
            }
            if (S >= 5) {
                uint256 hr = R + S / 2;
                _set(t, w, 2, hr, 0xE0);
                _set(t, w, 3, hr, 0xE0);
                _set(t, w, 4, hr, 0xE0);
            }
            _set(t, w, 2, R + S - 1, 0x10);
            _set(t, w, 4, R + S - 1, 0x10);
            _set(t, w, 3, R + S - 1, 0x10);
            R += S;
        }
        _set(t, w, 3, R, 0x14);
        id = tm.addTrack(w, h, t);
    }

    /// In-lane crate ladder (the G1' family, finding #37's driving-line law) —
    /// port of ShootingSim._buildLadder(nJ, salt, true) / JumpSim.
    /// _buildCrateLadder: one crate (0xF0) mid-stride in the FAST lane.
    function _buildCrateLadder(TrackManager tm, uint8 nJ, uint8 salt) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("track", salt)));
        uint8[] memory strides = new uint8[](nJ);
        uint256 hSum = 4;
        for (uint256 j; j < nJ; j++) {
            strides[j] = uint8(5 + 2 * ((rnd >> (j * 4)) % 3));
            hSum += strides[j];
        }
        id = _paintCrate(tm, strides, uint8(hSum), rnd);
    }

    function _paintCrate(TrackManager tm, uint8[] memory strides, uint8 h, uint256 rnd)
        internal
        returns (uint256 id)
    {
        uint8 w = 7;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x01));
        }
        _set(t, w, 3, 1, 0x18);
        uint256 R = 2;
        for (uint256 j; j < strides.length; j++) {
            uint256 S = strides[j];
            _set(t, w, 3, R, 0x10);
            bool fastLeft = (rnd >> (100 + j)) & 1 == 1;
            (uint256 fx, uint256 sx) = fastLeft ? (uint256(2), uint256(4)) : (uint256(4), uint256(2));
            for (uint256 r = R; r <= R + S - 2; r++) {
                _set(t, w, fx, r, 0x20);
                _set(t, w, sx, r, 0x10);
            }
            if (S >= 5) {
                _set(t, w, fx, R + S / 2, 0xF0);
            }
            _set(t, w, 2, R + S - 1, 0x10);
            _set(t, w, 4, R + S - 1, 0x10);
            _set(t, w, 3, R + S - 1, 0x10);
            R += S;
        }
        _set(t, w, 3, R, 0x14);
        id = tm.addTrack(w, h, t);
    }

    /// Crate wall (the G2 family) — port of ShootingSim._buildCrateWall +
    /// _paintWall: a full 3-lane crate row (0xF0) at each stride midpoint.
    function _buildCrateWall(TrackManager tm, uint8 nJ, uint8 salt) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("track", salt)));
        uint8[] memory strides = new uint8[](nJ);
        uint256 hSum = 4;
        for (uint256 j; j < nJ; j++) {
            strides[j] = uint8(5 + 2 * ((rnd >> (j * 4)) % 3));
            hSum += strides[j];
        }
        id = _paintWall(tm, strides, uint8(hSum), rnd);
    }

    function _paintWall(TrackManager tm, uint8[] memory strides, uint8 h, uint256 rnd)
        internal
        returns (uint256 id)
    {
        uint8 w = 7;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x01));
        }
        _set(t, w, 3, 1, 0x18);
        uint256 R = 2;
        for (uint256 j; j < strides.length; j++) {
            uint256 S = strides[j];
            _set(t, w, 3, R, 0x10);
            bool fastLeft = (rnd >> (100 + j)) & 1 == 1;
            (uint256 fx, uint256 sx) = fastLeft ? (uint256(2), uint256(4)) : (uint256(4), uint256(2));
            for (uint256 r = R; r <= R + S - 2; r++) {
                _set(t, w, fx, r, 0x20);
                _set(t, w, sx, r, 0x10);
            }
            if (S >= 5) {
                uint256 cw = R + S / 2;
                _set(t, w, 2, cw, 0xF0);
                _set(t, w, 3, cw, 0xF0);
                _set(t, w, 4, cw, 0xF0);
            }
            _set(t, w, 2, R + S - 1, 0x10);
            _set(t, w, 4, R + S - 1, 0x10);
            _set(t, w, 3, R + S - 1, 0x10);
            R += S;
        }
        _set(t, w, 3, R, 0x14);
        id = tm.addTrack(w, h, t);
    }

    // -------------------------------------------------- W5 (CARRY) track builders
    // Hand-painted via _set (as CarrySim.t.sol's own W5-source tracks are —
    // no keccak salting for this verb family), per the tile bytes TileTable
    // reserves for CARRY: ITEM = 0x90 (PICKUP_ITEM), DEPOT = 0xA0 (BELT).
    // WALL uses CarrySim's own 0x11 (not the ladder-family's 0x01) so this
    // family stays byte-identical to the measured CarrySim source where it
    // is a direct port (R1).

    uint8 internal constant W5_WALL = 0x11;
    uint8 internal constant W5_ROAD = 0x10;
    uint8 internal constant W5_START = 0x18;
    uint8 internal constant W5_FIN = 0x14;
    uint8 internal constant W5_ITEM = 0x90; // TileTable.PICKUP_ITEM
    uint8 internal constant W5_DEPOT = 0xA0; // TileTable.BELT

    /// W5 LANE LADDER (2026-09-30): WorldFamilyGen.laneLadder with 4 strides
    /// packed one byte each in `strides` (stride j = byte j, low first), item /
    /// deposit / item / deposit, fast-left and on-fast-lane bit j per stride.
    function _buildW5Lane(TrackManager tm, uint32 strides, uint256 fastLeftBits, uint256 onFastBits)
        internal
        returns (uint256 id)
    {
        uint8[] memory S = new uint8[](4);
        for (uint256 j; j < 4; j++) S[j] = uint8(strides >> (j * 8));
        (bytes memory t, uint8 w, uint8 h) = WorldFamilyGen.laneLadder(S, fastLeftBits, hex"90a090a0", onFastBits);
        id = tm.addTrack(w, h, t);
    }

    /// W5 R0 "porter corridor" — the CARRY-verb intro rung. A 1-wide
    /// corridor with ONE item then ONE deposit on the driving line, no
    /// fork: the simplest possible pickup->deliver loop. Same R0 idiom as
    /// JumpSim._buildR0Hurdle / ShootingSim._buildR0Crate (single obstacle,
    /// straight shot to finish), extended by 2 rows to fit both tiles.
    function _buildW5R0(TrackManager tm) internal returns (uint256 id) {
        uint8 w = 7;
        uint8 h = 9;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(W5_WALL);
        }
        _set(t, w, 3, 1, W5_START);
        _set(t, w, 3, 2, W5_ROAD);
        _set(t, w, 3, 3, W5_ITEM);
        _set(t, w, 3, 4, W5_ROAD);
        _set(t, w, 3, 5, W5_ROAD);
        _set(t, w, 3, 6, W5_DEPOT);
        _set(t, w, 3, 7, W5_ROAD);
        _set(t, w, 3, 8, W5_FIN); // BFS anchor; noFinish under EVENT_COUNT
        id = tm.addTrack(w, h, t);
    }

    /// W5 R1 "shuttle" — byte-for-byte port of CarrySim's M-CAR1 (the
    /// measured 24/24 perfect loop, CarrySim.t.sol:82-99): a 1-wide
    /// vertical dead-end lane, deposit bay at the top (row1), start below
    /// it (row2), 3 items down the lane (rows 3-5), finish ANCHOR at the
    /// dead end (row6). Descending toward the items is +progress; the
    /// come-back to the deposit pays a small -progress the deliverReward
    /// dominates.
    function _buildW5R1(TrackManager tm) internal returns (uint256 id) {
        uint8 w = 3;
        uint8 h = 8;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(W5_WALL);
        }
        _set(t, w, 1, 1, W5_DEPOT); // deposit bay
        _set(t, w, 1, 2, W5_START);
        _set(t, w, 1, 3, W5_ITEM);
        _set(t, w, 1, 4, W5_ITEM);
        _set(t, w, 1, 5, W5_ITEM);
        _set(t, w, 1, 6, W5_FIN); // BFS anchor, dead end
        id = tm.addTrack(w, h, t);
    }

    /// W5 R2 "fork" — NEW geometry (not a CarrySim port): branching routes
    /// where the EFFICIENT line depends on carrying state. Two single-row
    /// fork/merge segments, the same fork-then-merge idiom _paint's
    /// fast/slow speed lanes use (generalized from speed to carry payload):
    /// a fork row has all 3 columns open (center + both lanes, so it is
    /// reachable purely by the horizontal step within that row) with one
    /// lane carrying content; the very next row re-merges all 3 columns.
    /// Fork 1 gates an ITEM in the left lane (route there while empty);
    /// fork 2 gates the DEPOSIT in the right lane (route there while
    /// holding). Both lanes are ALWAYS open and merge back to center — a
    /// wrong branch never walls the pet, it only forfeits that segment's
    /// delivery-reward opportunity (the "tempo loss" the content law
    /// requires; there is no explicit extra-tick penalty since both lanes
    /// are the same length — GUESS: flagged for the integrator, see
    /// W5DeliverySim.t.sol's header).
    function _buildW5R2(TrackManager tm) internal returns (uint256 id) {
        uint8 w = 7;
        uint8 h = 8;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(W5_WALL);
        }
        _set(t, w, 3, 1, W5_START);
        // fork 1: item (left) vs plain (right), all 3 columns open
        _set(t, w, 2, 2, W5_ITEM);
        _set(t, w, 3, 2, W5_ROAD);
        _set(t, w, 4, 2, W5_ROAD);
        // merge 1
        _set(t, w, 2, 3, W5_ROAD);
        _set(t, w, 3, 3, W5_ROAD);
        _set(t, w, 4, 3, W5_ROAD);
        // center gap between forks
        _set(t, w, 3, 4, W5_ROAD);
        // fork 2: plain (left) vs deposit (right), all 3 columns open
        _set(t, w, 2, 5, W5_ROAD);
        _set(t, w, 3, 5, W5_ROAD);
        _set(t, w, 4, 5, W5_DEPOT);
        // merge 2
        _set(t, w, 2, 6, W5_ROAD);
        _set(t, w, 3, 6, W5_ROAD);
        _set(t, w, 4, 6, W5_ROAD);
        _set(t, w, 3, 7, W5_FIN);
        id = tm.addTrack(w, h, t);
    }

    /// W5 TRIAL "delivery run" — FRESH geometry, never a rung (certification
    /// is transfer). Combines both rungs' skills: a fork-gated item (R2's
    /// idiom), a second item directly on the line (R0's idiom, no fork),
    /// then a fork-gated deposit. MEASURE: this geometry is UNMEASURED —
    /// the grind lane's #32-protocol run (W5DeliverySim.t.sol) sizes the
    /// real trialBarX10 against it; the 44-tick budget (CarrySim's own
    /// TICKS) is generous for a 9-row corridor with 2 short fork detours.
    function _buildW5Trial(TrackManager tm) internal returns (uint256 id) {
        uint8 w = 7;
        uint8 h = 10;
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(W5_WALL);
        }
        _set(t, w, 3, 1, W5_START);
        // fork item #1
        _set(t, w, 2, 2, W5_ITEM);
        _set(t, w, 3, 2, W5_ROAD);
        _set(t, w, 4, 2, W5_ROAD);
        // merge
        _set(t, w, 2, 3, W5_ROAD);
        _set(t, w, 3, 3, W5_ROAD);
        _set(t, w, 4, 3, W5_ROAD);
        _set(t, w, 3, 4, W5_ROAD);
        // item #2, on the line, no fork
        _set(t, w, 3, 5, W5_ITEM);
        _set(t, w, 3, 6, W5_ROAD);
        // fork deposit
        _set(t, w, 2, 7, W5_ROAD);
        _set(t, w, 3, 7, W5_ROAD);
        _set(t, w, 4, 7, W5_DEPOT);
        // merge
        _set(t, w, 2, 8, W5_ROAD);
        _set(t, w, 3, 8, W5_ROAD);
        _set(t, w, 4, 8, W5_ROAD);
        _set(t, w, 3, 9, W5_FIN);
        id = tm.addTrack(w, h, t);
    }

    // ------------------------------------------------- the pre-2026-09-30 W1
    /// The retired W1/W2 content (ROOKIE -> 1J -> 3J -> the 6-ladder pool ->
    /// venturi 0x0A/0x0B, Trial = the lead-in 7J ladder; W2 Trial venturi 0x0C),
    /// kept ONLY so the historical research harnesses (W1TrialGrindSim,
    /// W1StarterLineSim, W2StarterLineSim) still build their measured tracks.
    /// Not registered anywhere: ROOKIE's up-going corridors alias the ladder
    /// lanes with the opposite action (research/campaign-trials.md §3.1).
    struct Legacy {
        uint256 rookie;
        uint256 t1j;
        uint256 t3j;
        uint256[6] pool;
        uint256 venturiA;
        uint256 venturiB;
        uint256 venturi2D;
        uint256 trial1;
        uint256 trial2;
    }

    function legacyW1(TrackManager tm) internal returns (Legacy memory L) {
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        L.rookie = tm.addTrack(w, h, tiles);
        L.t1j = _buildLadder(tm, 1, 0xA1);
        L.t3j = _buildLadder(tm, 3, 0xB2);
        for (uint256 i; i < 6; i++) L.pool[i] = _buildLadder(tm, uint8(6 + (i % 3)), uint8(0x60 + i * 7));
        L.venturiA = _buildVenturi(tm, 0x0A);
        L.venturiB = _buildVenturi(tm, 0x0B);
        L.venturi2D = _buildVenturi(tm, 0x2D);
        L.trial1 = buildLeadLadder(tm, 7, 0x21, 4);
        L.trial2 = _buildVenturi(tm, 0x0C);
    }

    // ------------------------------------------------ W1 / W2 (gated worlds)
    /// World 1 "Movement" (rootable) — the FLOW curriculum (owner rulings
    /// 2026-09-30 #1-#2, research/campaign-trials.md §3): three rung lessons,
    /// each a FlowTracks draw — TURNS (lead-in corridors + corners, no
    /// junctions), J3 (three speed junctions: junction-block traversal), GOO
    /// (road vs goo junctions) — graduated in that order on probes of FRESH
    /// family draws (8-draw pools, tile-distinct from every rung). The Trial is
    /// a 16-draw pool of the TRIAL family (lead-in, 3-4 mixed-texture
    /// junctions, 1-2 jogs: every lesson at once, nothing else), per race <=
    /// ceil(1.3 x the draw's optimal time), 7 of 8 to certify.
    /// RUNG NECESSITY (owner ruling 2026-10-02 #2, research/campaign-trials.md
    /// §11, twin, paired seeds): removing any rung costs the Trial >= 9 pp
    /// (TURNS 76, GOO 26, J3 9); the old J1 rung was cut (removing it cost 0 pp:
    /// J1 and J3 teach the same traversal). MEASURED on seeds 0-179: certify
    /// 99/100/97% per line, every family's fresh probe retained 94-96%. The J1
    /// lesson and its pool are still BUILT so every later track id is stable.
    function _buildW1(TrackManager tm, WorldCampaign wc, BuildResult memory r) internal {
        r.w1Rungs[0] = FlowTracks.add(tm, FlowTracks.KIND_J1, W1_J1_SEED);
        r.w1Rungs[1] = FlowTracks.add(tm, FlowTracks.KIND_TURNS, W1_TURNS_SEED);
        r.w1Rungs[2] = FlowTracks.add(tm, FlowTracks.KIND_J3, W1_J3_SEED);
        r.w1Rungs[3] = FlowTracks.add(tm, FlowTracks.KIND_GOO, W1_GOO_SEED);
        bytes32[] memory trained = new bytes32[](4);
        uint8[4] memory kinds = [FlowTracks.KIND_J1, FlowTracks.KIND_TURNS, FlowTracks.KIND_J3, FlowTracks.KIND_GOO];
        uint256[4] memory seeds = [W1_J1_SEED, W1_TURNS_SEED, W1_J3_SEED, W1_GOO_SEED];
        for (uint256 i; i < 4; i++) {
            (uint8 w, uint8 h, bytes memory t) = FlowTracks.tiles(kinds[i], seeds[i]);
            trained[i] = FlowTracks.hashOf(w, h, t);
        }
        // the retired J1 pool is still built (track-id stability); the rungs are
        // TURNS, J3, GOO (w1Rungs[1..3])
        FlowTracks.distinctPool(tm, kinds[0], PROBE_SEED0, PROBE_POOL, trained, 64);
        uint256[] memory rungs = new uint256[](3);
        uint256[][] memory pools = new uint256[][](3);
        for (uint256 i; i < 3; i++) {
            rungs[i] = r.w1Rungs[i + 1];
            pools[i] = FlowTracks.distinctPool(tm, kinds[i + 1], PROBE_SEED0, PROBE_POOL, trained, 64);
        }
        uint256[] memory trial = FlowTracks.distinctPool(tm, FlowTracks.KIND_TRIAL, TRIAL_SEED0, TRIAL_POOL, trained, 64);
        r.w1TrialDraws = trial.length;
        // the legacy trialTrack field names the pool's first draw (UI preview);
        // certification runs on the whole pool (setTrialPool).
        r.world1Id = wc.registerWorldFull(rungs, trial[0], true, W1_TRIAL_BAR_X10, 100, 0);
        wc.setCurriculum(r.world1Id, pools, new uint64[](0), gate());
        wc.setTrialPool(r.world1Id, trial, W1_TRIAL_MULT_BPS, W1_TRIAL_NEED);
    }

    /// World 2 "Venturi" — the SPEED world (owner ruling 2026-10-02 #1; research/
    /// campaign-trials.md §16). The venturi ring family was ONE lesson (§2.3:
    /// single-rung memorizers ~15%) and its ring driving erased W1's flow driving
    /// (§6), so W2 is now a FLOW-convention family of new speed skills a W1
    /// driver lacks (MEASURED zero-shot: W1-certified buds take a boost lane 0%
    /// of the time when the other lane is road, and finish fast-vs-goo
    /// junctions within 1.3x 36-38%):
    ///   rung 0 BOOST (KIND_SBOOST): boost-lane junctions (speed 3 vs fast or
    ///          road) — take the boost and ride it at speed 3 to the merge;
    ///   rung 1 SLICK (KIND_SSLICK): fast-vs-goo junctions — read the lane pair
    ///          a W1 driver never met (W1 pairs are fast/road and road/goo).
    /// Every rung draw has a lead-in (and maybe a jog) so the W1 driving the bud
    /// branched in with is exercised by every probe. The Trial pool (KIND_STRIAL)
    /// composes them: lead-in, 3-4 junctions with >= 1 boost and >= 1 slick
    /// junction plus W1 junctions, 1-2 jogs — a single-rung learner meets an
    /// untaught lane pair on EVERY Trial draw. Oracle local policy over W1 + all
    /// W2 families: 1.00x of optimal on every draw (no aliasing). Lessons picked
    /// on calibration seeds (boost-first order MEASURED under lineage retention),
    /// CONFIRMED on a never-used population (seeds 500-539): 98/95/95% certified,
    /// W1 retained 97%, memorizers / untrained 0 via the gate (§16).
    function _buildW2(TrackManager tm, WorldCampaign wc, BuildResult memory r) internal {
        // the retired venturi rungs stay BUILT (track ids for the research harnesses)
        r.venturiA = _buildVenturi(tm, 0x0A);
        r.venturiE = _buildVenturi(tm, 0x0E);
        r.venturi2D = _buildVenturi(tm, 0x2D);
        uint8[2] memory kinds = [FlowTracks.KIND_SBOOST, FlowTracks.KIND_SSLICK];
        uint256[2] memory seeds = [W2_BOOST_SEED, W2_SLICK_SEED];
        uint256[] memory rungs = new uint256[](2);
        bytes32[] memory trained = new bytes32[](2);
        for (uint256 i; i < 2; i++) {
            (uint8 w, uint8 h, bytes memory t) = FlowTracks.tiles(kinds[i], seeds[i]);
            rungs[i] = tm.addTrack(w, h, t);
            r.w2Rungs[i] = rungs[i];
            trained[i] = FlowTracks.hashOf(w, h, t);
        }
        uint256[][] memory pools = new uint256[][](2);
        for (uint256 i; i < 2; i++) pools[i] = FlowTracks.distinctPool(tm, kinds[i], PROBE_SEED0, PROBE_POOL, trained, 64);
        uint256[] memory trial = FlowTracks.distinctPool(tm, FlowTracks.KIND_STRIAL, TRIAL_SEED0, TRIAL_POOL, trained, 64);
        r.w2TrialDraws = trial.length;
        r.world2Id = wc.registerWorldFull(rungs, trial[0], false, 600, 100, 0);
        wc.setCurriculum(r.world2Id, pools, new uint64[](0), gate());
        wc.setTrialPool(r.world2Id, trial, W2_TRIAL_MULT_BPS, W2_TRIAL_NEED);
    }

    // ------------------------------------------ W3 / W4 (verb worlds, PROMOTED)
    // 2026-10-02 v2 (owner ruling #2, research/campaign-trials.md §17): every
    // obstacle spans the route (no detour), in three geometries; lessons picked on
    // calibration seeds, confirmed on held-out seeds.
    uint256 internal constant W3_JUNC_SEED = 0;
    uint256 internal constant W3_JOG_SEED = 1;
    uint256 internal constant W4_JUNC_SEED = 0;
    uint256 internal constant W4_JOG_SEED = 4;
    uint16 internal constant VERB_MAX_TICKS = 40;
    uint16 internal constant W3_TRIAL_MULT_BPS = 13_000;
    uint8 internal constant W3_TRIAL_NEED = 7;
    uint16 internal constant W4_TRIAL_MULT_BPS = 13_000;
    uint8 internal constant W4_TRIAL_NEED = 7;

    /// A gated verb world (v2): R0 corridor + two FlowTracks lessons; R0 probes on
    /// the RUN family (a vertical run with 1-2 obstacles), lesson i on its own
    /// family; the pooled Trial; the BRAIN SPEC — buds are promoted kind 2 -> 3 on
    /// budding and train only the verb head (`mask`), so the W1 driving they
    /// branch in with is preserved byte-exact.
    function _verbWorld(
        TrackManager tm,
        WorldCampaign wc,
        uint256 r0,
        uint8[3] memory kinds, // R0 probe family, lesson 1 family, lesson 2 family
        uint256[2] memory lessons,
        uint8 trialKind,
        uint16 mult,
        uint8 need,
        uint16 mask
    ) internal returns (uint32 worldId, uint256 draws) {
        uint256[] memory rungs = new uint256[](3);
        rungs[0] = r0;
        rungs[1] = lessons[0];
        rungs[2] = lessons[1];
        bytes32[] memory trained = new bytes32[](3);
        for (uint256 i; i < 3; i++) {
            (uint8 w, uint8 h,, bytes memory t,,) = tm.getTrack(rungs[i]);
            trained[i] = keccak256(abi.encodePacked(w, h, t));
        }
        uint256[][] memory pools = new uint256[][](3);
        for (uint256 i; i < 3; i++) pools[i] = FlowTracks.distinctPool(tm, kinds[i], PROBE_SEED0, PROBE_POOL, trained, 64);
        uint256[] memory trial = FlowTracks.distinctPool(tm, trialKind, TRIAL_SEED0, TRIAL_POOL, trained, 64);
        draws = trial.length;
        // a 40-tick budget: every verb draw's optimal finish is <= 26 ticks, and
        // a kind-3 DNF at the default 100 ticks costs ~12.6M gas (MEASURED)
        worldId = wc.registerWorldFull(rungs, trial[0], false, 700, 100, VERB_MAX_TICKS);
        wc.setCurriculum(worldId, pools, new uint64[](0), verbGate());
        wc.setTrialPool(worldId, trial, mult, need);
        wc.setBrainSpec(worldId, 3, mask);
    }

    /// World 3 "Jumping" v2 (NOT rootable — buds branch in from a certified W1
    /// bud and are PROMOTED to kind 3; training raises only the JUMP column
    /// 0x100). Every hurdle spans the route — rows across both junction lanes,
    /// 1-wide corridor cells — so there is no detour: R0 corridor, HJUNC (down
    /// jumps: hurdle rows + hurdle runs), HJOG (EAST jumps: lead-in / jog
    /// hurdles, the bud must face the hurdle first). Trial pool: HTRIAL2 (lead-in,
    /// an east and a down hurdle segment; ~1,050 layouts, was 18).
    function _buildW3(TrackManager tm, WorldCampaign wc, BuildResult memory r) internal {
        r.jumpR0 = _buildR0Hurdle(tm);
        r.w3Lessons[0] = FlowTracks.add(tm, FlowTracks.KIND_HJUNC, W3_JUNC_SEED);
        r.w3Lessons[1] = FlowTracks.add(tm, FlowTracks.KIND_HJOG, W3_JOG_SEED);
        (r.world3Id, r.w3TrialDraws) = _verbWorld(
            tm, wc, r.jumpR0, [FlowTracks.KIND_HRUN, FlowTracks.KIND_HJUNC, FlowTracks.KIND_HJOG], r.w3Lessons,
            FlowTracks.KIND_HTRIAL2, W3_TRIAL_MULT_BPS, W3_TRIAL_NEED, 0x100
        );
    }

    // ---- CUMULATIVE SKILL (owner ruling 2026-10-02 #3, research/campaign-trials.md §10)
    /// W2 lineage rehearsal 1 in 4 (MEASURED: no priorEvery in {2,3,4,6,8} keeps W1
    /// through the venturi family — §10; the value matches the in-world rehearsal)
    uint8 internal constant W2_PRIOR_EVERY = 8; // W2 SPEED (2026-10-02 content lane, campaign-trials.md s16): 1 in 8 keeps W1 97% at 95-96% certification (1 in 4: see s16)
    /// retain(): 8 W1 draws for a kind-2 bud (~2.3M gas per race, bar-capped)
    uint8 internal constant W2_RETAIN_RACES = 8;
    /// verb worlds: kind-3 races cost ~125-150k gas per tick, so 3 bar-capped W1
    /// draws (MEASURED on chain, §10); no lineage rehearsal (the head-only mask
    /// keeps the movement columns byte-exact)
    uint8 internal constant VERB_RETAIN_RACES = 3;

    /// Arm lineage retention on every branch-in world and restrict W3/W4 to W1
    /// sources (skill stacking opens W2 -> W3/W4 once a W2 lineage measurably
    /// keeps W1). Every certification below W5 then requires the bud to still
    /// drive the worlds its lineage certified.
    function _armSkills(WorldCampaign wc, BuildResult memory r) internal {
        wc.setRetention(r.world2Id, W2_PRIOR_EVERY, W2_RETAIN_RACES);
        wc.setRetention(r.world3Id, 0, VERB_RETAIN_RACES);
        wc.setRetention(r.world4Id, 0, VERB_RETAIN_RACES);
        wc.setSources(r.world3Id, uint64(1) << r.world1Id);
        wc.setSources(r.world4Id, uint64(1) << r.world1Id);
    }

    /// World 4 "Shooting" v2 (NOT rootable): the same branch-in, promote to kind 3,
    /// strafe-fire heads only (nnTrainMask 0x0F0). Every crate spans the route
    /// (crate rows across road/goo junction lanes, crates in 1-wide runs, the
    /// lead-in and jogs), so a non-shooter must ram (frozen W1 movement reads an
    /// intact crate as a wall: MEASURED W1-certified branch-ins certify 0/40) —
    /// the retired CTRIAL let a fast-lane crate be driven around. R0 crate
    /// corridor, CJUNC (down shots), CJOG (EAST shots, incl. around the corner:
    /// the fire cone covers the heading's side axes). Trial pool: CTRIAL2
    /// (~1,500 layouts, was 36).
    function _buildW4(TrackManager tm, WorldCampaign wc, BuildResult memory r) internal {
        r.crateR0 = _buildR0Crate(tm);
        r.w4Lessons[0] = FlowTracks.add(tm, FlowTracks.KIND_CJUNC, W4_JUNC_SEED);
        r.w4Lessons[1] = FlowTracks.add(tm, FlowTracks.KIND_CJOG, W4_JOG_SEED);
        (r.world4Id, r.w4TrialDraws) = _verbWorld(
            tm, wc, r.crateR0, [FlowTracks.KIND_CRUN, FlowTracks.KIND_CJUNC, FlowTracks.KIND_CJOG], r.w4Lessons,
            FlowTracks.KIND_CTRIAL2, W4_TRIAL_MULT_BPS, W4_TRIAL_NEED, 0x0F0
        );
    }

    // --------------------------------------------------------- build + wire
    /// Builds every track and registers both worlds. Call ONCE per fresh
    /// TrackManager/WorldCampaign pair (each call mints fresh trackIds and
    /// worldIds; calling twice on the same pair just creates a second,
    /// independent pair of worlds).
    function build(TrackManager tm, WorldCampaign wc) internal returns (BuildResult memory r) {
        _buildW1(tm, wc, r);
        _buildW2(tm, wc, r);

        _buildW3(tm, wc, r);
        _buildW4(tm, wc, r);
        _armSkills(wc, r);

        // ---- World 5 "Delivery" ------------------------------------------
        // NOT rootable (a CARRY-verb world; branch-in from a certified
        // movement bud, the same budFromBud path as W3/W4). Rungs = R0
        // "porter corridor" (single item -> single deposit, no fork), R1
        // "shuttle" (byte-for-byte CarrySim M-CAR1 port, the measured 24/24
        // perfect loop), R2 "fork" (branching routes gated on carry state).
        // Trial = "delivery run", FRESH geometry combining a fork-gated
        // item, a second on-line item, and a fork-gated deposit — never a
        // rung. carryEnabled=true, deliverReward=40 (CarrySim's measured
        // DREWARD — the value that dominates the small finish-progress
        // gradient), deliverTeam=false (individual credit, owner default
        // per finding #47), winCondition=EVENT_COUNT, winEventClass=
        // EV_DELIVER(3), winEventTeam=false. tileClasses declares the two
        // CARRY tile bytes (0x90 item, 0xA0 deposit).
        //
        // [SUPERSEDED 2026-09-30 — the old Trial + tabular; bar 14 below]
        // trialBarX10 = 12 MEASURED (2026-09-06, #32 grind protocol,
        // test/W5DeliverySim.t.sol, 3 arms x 40 rotating-seed trials on the
        // registered geometry: INTENDED 16-20 -> 40/40 at 12, BLIND max 2
        // and MEMORIZER(R0-only) max 7 -> both 0/40; mid-gap of the perfect-
        // separation window (7,16]). EVENT_COUNT scoring is INVERTED vs the
        // finish-time worlds above: meanX10 = deliveries*10/8, certified
        // when meanX10 >= trialBarX10 (higher is better) — 12 means
        // "average >=1.2 deliveries/race" of the 2 on the trial track. NB
        // the old 20 placeholder equaled the THEORETICAL CEILING
        // (2 items x 8 races x 10/8 = 20, items don't respawn), at which
        // even the fully-trained arm passed only 16/40.
        r.w5R0 = _buildW5R0(tm);
        r.w5R1 = _buildW5R1(tm);
        r.w5R2 = _buildW5R2(tm);
        r.w5TrialV0 = _buildW5Trial(tm);
        // 2026-09-30 NN CURRICULUM (research/dailies-difficulty.md §5.2): the
        // fork corridors above (R1 shuttle, R2 fork, the "delivery run" Trial)
        // certified 0-1 of 12 NN buds in 2400 races even after the NN carry
        // sense fix — a Genesis down-driver never meets a pure side choice, and
        // R1's deposit-behind loop taught "holding -> go up". The world now
        // trains on R0 + four LANE LADDERS (WorldFamilyGen.laneLadder: necked
        // speed-ladder strides, the item / deposit on the fast or slow lane
        // head, all four fast/slow x item/deposit combinations covered) and
        // certifies on a fresh lane ladder whose layout defeats every fixed
        // lane habit (always-fast 0 or 1 delivery, always-left / right 0,
        // always-slow 1; the lit-lane reader 2). R1 / R2 / the old Trial stay
        // built (track ids stable) but are no longer registered.
        r.w5Lane[0] = _buildW5Lane(tm, 0x07050705, 5, 10);  // S 5,7,5,7  fast L,R,L,R  item slow / deposit fast
        r.w5Lane[1] = _buildW5Lane(tm, 0x05070507, 10, 5);  // S 7,5,7,5  fast R,L,R,L  item fast / deposit slow
        r.w5Lane[2] = _buildW5Lane(tm, 0x05050505, 3, 0);   // S 5x4      fast L,L,R,R  all on the slow lane
        r.w5Lane[3] = _buildW5Lane(tm, 0x07070707, 12, 15); // S 7x4      fast R,R,L,L  all on the fast lane
        r.w5Trial = _buildW5Lane(tm, 0x07050705, 9, 12);    // S 5,7,5,7  fast L,R,R,L  slow, slow, fast, fast
        uint256[] memory rungs5 = new uint256[](5);
        rungs5[0] = r.w5R0;
        for (uint256 i; i < 4; i++) rungs5[1 + i] = r.w5Lane[i];
        WorldRegistry.ModeSpec memory w5Mode;
        // NB MS_WIN_EVENT_COUNT is the file-level constant (Solidity cannot resolve
        // `WorldRegistry.WIN_EVENT_COUNT` — ContractName.publicConstant never compiles).
        w5Mode.winCondition = MS_WIN_EVENT_COUNT;
        w5Mode.winEventClass = 3; // QRaceEngine EV_DELIVER (no public constant to mirror)
        w5Mode.winEventTeam = false;
        w5Mode.carryEnabled = true;
        w5Mode.deliverReward = 40; // CarrySim's measured DREWARD
        w5Mode.deliverTeam = false; // individual credit (owner default, finding #47)
        w5Mode.tileClasses = hex"90a0"; // PICKUP_ITEM (0x90), BELT (0xA0)
        // trialBarX10 = 14 RE-MEASURED ON NN 2026-09-30 (research/dailies-difficulty.md
        // §5.3, #32 grind, 40 rotating-seed Trials per arm on the lane-ladder
        // Trial): every control (untrained branch-in, BLANK, R0-only MEM, W1/W6-
        // certified off-world, fixed-budget TRN arms stuck on a lane habit) max
        // 11-12 — a lane habit delivers exactly 1 of 2 per race (meanX10 10);
        // every lit-lane reader min 17. Bar 14 = mid of the (12, 17] gap.
        r.world5Id = wc.registerWorldMode(rungs5, r.w5Trial, false, 14, 100, 44, w5Mode);
        _gateW5(tm, wc, r, rungs5);
    }

    // ------------------------------------------- W5 EVENT_COUNT gate (2026-10-02)
    /// Per-race minimum deliveries on every probe draw (the gate's probeMultBps on
    /// an EVENT_COUNT world): every item of the draw (research/campaign-trials.md s18).
    uint16 internal constant W5_MIN_DELIVERIES = 2;

    /// W5 probe pools (owner ruling 2026-10-02 #3; the EVENT_COUNT gate the
    /// curriculum lane put on chain): FRESH family draws, none a rung or the Trial.
    /// R0 probes PORTER CORRIDORS (a 1-wide corridor, item / deposit / item / deposit
    /// at gaps 1-3: carry with no choice); lane rung k probes 4-stride lane ladders
    /// whose item / deposit sit on that rung's lane pattern (on-fast bits) at fresh
    /// strides and fast sides. Every probe race must deliver both items. MEASURED
    /// (s18): ungated, 36% of certified buds did not transfer to fresh ladders;
    /// gated, every certified bud passes the Trial rule on >= 15 of 16 fresh
    /// ladders. No lineage retention: with W1 rehearsal 1-in-8 + 8 retain draws
    /// certification fell to 8/24 on calibration (owner flag).
    function _gateW5(TrackManager tm, WorldCampaign wc, BuildResult memory r, uint256[] memory rungs5) internal {
        bytes32[] memory trained = new bytes32[](6);
        for (uint256 i; i < 5; i++) trained[i] = _tileHashOf(tm, rungs5[i]);
        trained[5] = _tileHashOf(tm, r.w5Trial);
        uint256[][] memory pools = new uint256[][](5);
        pools[0] = _w5CorrPool(tm, trained);
        uint8[4] memory pats = [10, 5, 0, 15];
        for (uint256 k; k < 4; k++) pools[1 + k] = _w5LadderPool(tm, trained, k + 1, pats[k]);
        WorldCampaign.Gate memory g = gate();
        g.probeMultBps = W5_MIN_DELIVERIES;
        wc.setCurriculum(r.world5Id, pools, new uint64[](0), g);
    }

    function _tileHashOf(TrackManager tm, uint256 id) private view returns (bytes32) {
        (uint8 w, uint8 h,, bytes memory t,,) = tm.getTrack(id);
        return keccak256(abi.encodePacked(w, h, t));
    }

    function _fresh(bytes32[] memory seen, uint256 m, bytes32 hsh) private pure returns (bool) {
        for (uint256 i; i < m; i++) if (seen[i] == hsh) return false;
        return true;
    }

    /// 8 porter corridors: keccak256("w5corr.r0", uint256 s), gaps g_j = 1 + (r >> 4j) % 3.
    function _w5CorrPool(TrackManager tm, bytes32[] memory trained) private returns (uint256[] memory ids) {
        ids = new uint256[](PROBE_POOL);
        bytes32[] memory seen = new bytes32[](trained.length + PROBE_POOL);
        for (uint256 i; i < trained.length; i++) seen[i] = trained[i];
        uint256 m = trained.length;
        uint256 got;
        for (uint256 s = PROBE_SEED0; got < PROBE_POOL; s++) {
            uint256 rnd = uint256(keccak256(abi.encodePacked("w5corr.r0", s)));
            uint256 h = 8;
            for (uint256 j; j < 5; j++) h += 1 + (rnd >> (j * 4)) % 3;
            bytes memory t = new bytes(7 * h);
            for (uint256 i; i < t.length; i++) t[i] = bytes1(W5_WALL);
            _set(t, 7, 3, 1, W5_START);
            uint256 y = 2;
            for (uint256 j; j < 5; j++) {
                uint256 g = 1 + (rnd >> (j * 4)) % 3;
                for (uint256 k; k < g; k++) _set(t, 7, 3, y++, W5_ROAD);
                if (j < 4) _set(t, 7, 3, y++, j % 2 == 0 ? W5_ITEM : W5_DEPOT);
            }
            _set(t, 7, 3, y, W5_FIN);
            bytes32 hsh = keccak256(abi.encodePacked(uint8(7), uint8(h), t));
            if (!_fresh(seen, m, hsh)) continue;
            seen[m++] = hsh;
            ids[got++] = tm.addTrack(7, uint8(h), t);
        }
    }

    /// 8 lane ladders for rung `tag`: keccak256("w5pool.r<tag>", uint256 s) -> strides
    /// 5 + 2((r >> 4j) % 2), fast-left bit (r >> (100 + j)) & 1, the rung's on-fast pattern.
    function _w5LadderPool(TrackManager tm, bytes32[] memory trained, uint256 tag, uint8 pat)
        private
        returns (uint256[] memory ids)
    {
        ids = new uint256[](PROBE_POOL);
        bytes32[] memory seen = new bytes32[](trained.length + PROBE_POOL);
        for (uint256 i; i < trained.length; i++) seen[i] = trained[i];
        uint256 m = trained.length;
        uint256 got;
        string memory name = string.concat("w5pool.r", _digit(tag));
        for (uint256 s = PROBE_SEED0; got < PROBE_POOL; s++) {
            uint256 rnd = uint256(keccak256(abi.encodePacked(name, s)));
            uint8[] memory S = new uint8[](4);
            uint256 fl;
            for (uint256 j; j < 4; j++) {
                S[j] = uint8(5 + 2 * ((rnd >> (j * 4)) % 2));
                fl |= ((rnd >> (100 + j)) & 1) << j;
            }
            (bytes memory t, uint8 w, uint8 h) = WorldFamilyGen.laneLadder(S, fl, hex"90a090a0", pat);
            bytes32 hsh = keccak256(abi.encodePacked(w, h, t));
            if (!_fresh(seen, m, hsh)) continue;
            seen[m++] = hsh;
            ids[got++] = tm.addTrack(w, h, t);
        }
    }

    function _digit(uint256 d) private pure returns (string memory) {
        bytes memory b = new bytes(1);
        b[0] = bytes1(uint8(48 + d));
        return string(b);
    }
}
