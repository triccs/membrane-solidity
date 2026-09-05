// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// CURRICULUM M4 SIMULATION — research harness, not a regression test.
//
// THE QUESTION (movement-curriculum.md rung M4 "Alternate lines"): the
// measured GRR spine (M0-M3: rookie -> 1J -> 3J -> 6-track ladder pool with
// an all-pool graduation gate) certifies generalizers on the LADDER family.
// Rung M4 adds the line-spread family — texture-distinct near-equal alternate
// racing lines (line-spread-tracks.md) — to the final pool. Finding #16 says
// coverage pays forward monotonically: every idiom trained closes part of the
// unseen gap. Does M4 coverage BUY line-spread generality WITHOUT COSTING
// ladder generality?
//
// Design (two arms, 6 fresh seeds each, seed bases 11_000 + s*7919, s=30..35):
//   Arm A (baseline): the exact M0-M3 arc, final pool = 6 ladders, all-6 gate.
//   Arm B (M4):       identical arc, final pool = the same 6 ladders PLUS 2
//                     line-spread (venturi) tracks, all-8 gate.
//   Up to 4 imprints per seed (re-imprint on stalled arc), gateAll each pool.
//
// Frozen eval for BOTH arms on 7 unseen tracks:
//   - 5 standard unseen ladders (salts 0x11,0x22,0x33,0x44,0x55; nJ 6,7,8,8,7)
//   - 2 unseen line-spread tracks (fresh salts 0x0C, 0x0D)
//   meanX10: 8 eval races at production nerves (eps 4), DNF=100, mean*10/8.
//
// Helpers (trainOn/meanX10/allFinish/trainUntil/_buildLadder/_paint/_set) are
// copied VERBATIM from test/ProductRaceSim.t.sol so the recipe is identical.
// The venturi family is a salt-varied port of LineSpreadSim's VENTURI ring:
// a 13x13 rectangular ring with a textured (goo, 0x12) inner lane so the two
// alternate lines (north vs south around a central wall block) own distinct
// Q-rows and stay near-equal in BFS length.
//
// Run: FOUNDRY_PROFILE=sims forge test --match-test test_curriculum_m4 -vv
// Output: parseable console lines with the "M4" prefix (see logging below).

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {TrackData} from "../script/TrackData.sol";

contract CurriculumM4Sim is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256 rookie;
    uint256 uno;
    uint256 mini;
    uint256[5] unseen; // unseen ladders, never trained on, by either arm
    uint256 lsEval0; // unseen line-spread eval track (fresh salt)
    uint256 lsEval1; // unseen line-spread eval track (fresh salt)

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        rookie = tm.addTrack(w, h, tiles);
        uno = _buildLadder(1, 0xA1);
        mini = _buildLadder(3, 0xB2);
        unseen[0] = _buildLadder(6, 0x11);
        unseen[1] = _buildLadder(7, 0x22);
        unseen[2] = _buildLadder(8, 0x33);
        unseen[3] = _buildLadder(8, 0x44);
        unseen[4] = _buildLadder(7, 0x55);
        // fresh, never-trained line-spread eval tracks
        lsEval0 = _buildVenturi(0x0C);
        lsEval1 = _buildVenturi(0x0D);
    }

    // ---- helpers copied VERBATIM from ProductRaceSim.t.sol ------------------

    function _set(bytes memory t, uint256 w, uint256 x, uint256 y, uint8 b) internal pure {
        t[y * w + x] = bytes1(b);
    }

    /// Varied speed ladder with keccak-derived per-track strides and
    /// fast-side pattern (salt makes each track a genuinely different
    /// layout of the same complexity idioms).
    function _buildLadder(uint8 nJ, uint8 salt) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("track", salt)));
        uint8[] memory strides = new uint8[](nJ);
        uint256 hSum = 4;
        for (uint256 j; j < nJ; j++) {
            // {5,7,9}[sel] == 5 + 2*sel — same strides, no per-iteration memory
            // array (via_ir went 1 stack slot too deep on batch-cold sims builds)
            strides[j] = uint8(5 + 2 * ((rnd >> (j * 4)) % 3));
            hSum += strides[j];
        }
        id = _paint(strides, uint8(hSum), rnd);
    }

    function _paint(uint8[] memory strides, uint8 h, uint256 rnd) internal returns (uint256 id) {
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

    function trainOn(uint256 id, uint256 trk, uint32 seedBase, uint32 s0, uint32 n) external {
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
            cfg.alphaPpm = engine.brainKind(id) == 0 ? 100_000 : 6_250;
            cfg.nnExtInputs = true;
            engine.runRace(address(this), ids, trk, cfg);
        }
    }

    function meanX10(uint256 id, uint256 trk) external returns (uint32 mx10) {
        uint32 total;
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 r = 0; r < 8; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](1);
            cfg.raceEps[0] = 4; // production nerves
            cfg.seed = 70_000 + r * 977;
            cfg.nnExtInputs = true;
            (, bool fin, uint16 steps) = engine.runRace(address(this), ids, trk, cfg);
            total += fin ? steps : 100;
        }
        mx10 = total * 10 / 8;
    }

    function allFinish(uint256 id, uint256 trk) external returns (bool ok) {
        return this.meanX10(id, trk) < 1000;
    }

    /// Gated rung: train until the graduation probe passes or cap.
    function trainUntil(uint256 id, uint256 trk, uint32 seedBase, uint32 r0, uint32 cap)
        external
        returns (uint32 r)
    {
        r = r0;
        uint32 end = r0 + cap;
        while (r < end) {
            this.trainOn(id, trk, seedBase, r, 40);
            r += 40;
            if (this.allFinish(id, trk)) break;
        }
    }

    function _allPool(uint256 id, uint256[] memory pool) internal returns (bool) {
        for (uint256 i; i < pool.length; i++) {
            if (!this.allFinish(id, pool[i])) return false;
        }
        return true;
    }

    // ---- line-spread (venturi) family --------------------------------------

    /// Salt-varied port of LineSpreadSim's VENTURI ring (line-spread-tracks.md:
    /// texture-distinct near-equal alternate racing lines). 13x13 rectangular
    /// ring around a central wall block; start on the west outer lane, finish
    /// on the east outer lane. A goo (0x12, sticky) inner lane gives the two
    /// lines (north vs south around the block) distinct local texture so each
    /// owns its Q-rows (stateHash is local-texture, not x/y). keccak(salt)
    /// varies: the start row (5/6/7 -> north/south par gap +/-2, always
    /// near-equal) and which half carries the east descent goo. Both outer
    /// corridors are always fully open, so the track is always valid and both
    /// lines are always finishable.
    /// Tiles: 0x11 wall, 0x10 road, 0x12 goo(sticky), 0x18 start, 0x14 finish
    /// (mirrors LineSpreadSim's byte set).
    function _buildVenturi(uint8 salt) internal returns (uint256 id) {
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

    function _buildPool6() internal returns (uint256[] memory pool) {
        pool = new uint256[](6);
        for (uint256 i; i < 6; i++) {
            pool[i] = _buildLadder(uint8(6 + (i % 3)), uint8(0x60 + i * 7));
        }
    }

    /// M4 pool: the same 6 ladders + 2 line-spread training tracks (salts
    /// 0x0A, 0x0B — distinct from every reserved salt range and from the
    /// 0x0C/0x0D eval tracks).
    function _buildPool8() internal returns (uint256[] memory pool) {
        pool = new uint256[](8);
        for (uint256 i; i < 6; i++) {
            pool[i] = _buildLadder(uint8(6 + (i % 3)), uint8(0x60 + i * 7));
        }
        pool[6] = _buildVenturi(0x0A);
        pool[7] = _buildVenturi(0x0B);
    }

    // ---- the arc (mirrors ProductRaceSim._replaySeed gateAll path) ----------

    /// One seed's full M0-M3 arc into the given final pool (all-pool gate),
    /// up to 4 imprints. Returns graduation, cumulative races in the final
    /// imprint, and imprints used.
    function _runArm(uint8 s, uint256 id, uint256[] memory pool)
        internal
        returns (bool ok, uint32 races, uint8 imprints)
    {
        uint8 P = uint8(pool.length);
        uint32 base = 11_000 + uint32(s) * 7919;
        uint32 r;
        for (uint8 im; im < 4 && !ok; im++) {
            imprints = im + 1;
            engine.setBrainKind(id, 2, base + uint32(im) * 101);
            uint32 walk = base + uint32(im) * 1_000_003;
            r = this.trainUntil(id, rookie, walk, 0, 240);
            r = this.trainUntil(id, uno, walk, r, 240);
            if (r > 440 || !this.allFinish(id, uno)) continue;
            r = this.trainUntil(id, mini, walk, r, 800);
            if (!this.allFinish(id, mini)) continue;
            uint32 end = r + 2400;
            while (r < end) {
                this.trainOn(id, pool[(r / 40) % P], walk, r, 40);
                r += 40;
                if (_allPool(id, pool)) {
                    ok = true;
                    break;
                }
            }
        }
        races = r;
    }

    function _logArm(string memory arm, uint8 s, uint256 id, bool ok, uint32 races, uint8 imprints)
        internal
    {
        console2.log(
            string.concat(
                "M4 arm=", arm,
                " seed=", vm.toString(uint256(s)),
                " graduated=", vm.toString(ok),
                " races=", vm.toString(races),
                " imprints=", vm.toString(uint256(imprints))
            )
        );
        for (uint256 u; u < 5; u++) {
            uint32 mn = ok ? this.meanX10(id, unseen[u]) : 1000;
            console2.log(
                string.concat(
                    "M4 arm=", arm,
                    " seed=", vm.toString(uint256(s)),
                    " kind=ladder u=", vm.toString(u),
                    " mean=", vm.toString(mn)
                )
            );
        }
        uint32 m0 = ok ? this.meanX10(id, lsEval0) : 1000;
        uint32 m1 = ok ? this.meanX10(id, lsEval1) : 1000;
        console2.log(
            string.concat(
                "M4 arm=", arm,
                " seed=", vm.toString(uint256(s)),
                " kind=linespread u=0 mean=", vm.toString(m0)
            )
        );
        console2.log(
            string.concat(
                "M4 arm=", arm,
                " seed=", vm.toString(uint256(s)),
                " kind=linespread u=1 mean=", vm.toString(m1)
            )
        );
    }

    /// M4b dose-response: 4 venturi tracks in the youth pool (vs arm B's
    /// 2). Same seed bases as arms A/B for paired comparison. Question:
    /// does the strong line-spread rate climb from 2/6, and does ladder
    /// generality start paying for it?
    function _buildPool10() internal returns (uint256[] memory pool) {
        pool = new uint256[](10);
        for (uint256 i; i < 6; i++) {
            pool[i] = _buildLadder(uint8(6 + (i % 3)), uint8(0x60 + i * 7));
        }
        pool[6] = _buildVenturi(0x0A);
        pool[7] = _buildVenturi(0x0B);
        pool[8] = _buildVenturi(0x0F);
        pool[9] = _buildVenturi(0x1A);
    }

    /// M4c: capacity-vs-budget discriminator for the M4b collapse. Same
    /// 10-track pool, final-era budget DOUBLED to 4800. If seeds now
    /// graduate, M4b was budget-bound; if still 0/x, it's capacity.
    function _runArmBudget(uint8 s, uint256 id, uint256[] memory pool, uint32 budget)
        internal
        returns (bool ok, uint32 races, uint8 imprints)
    {
        uint8 P = uint8(pool.length);
        uint32 base = 11_000 + uint32(s) * 7919;
        uint32 r;
        for (uint8 im; im < 4 && !ok; im++) {
            imprints = im + 1;
            engine.setBrainKind(id, 2, base + uint32(im) * 101);
            uint32 walk = base + uint32(im) * 1_000_003;
            r = this.trainUntil(id, rookie, walk, 0, 240);
            r = this.trainUntil(id, uno, walk, r, 240);
            if (r > 440 || !this.allFinish(id, uno)) continue;
            r = this.trainUntil(id, mini, walk, r, 800);
            if (!this.allFinish(id, mini)) continue;
            uint32 end = r + budget;
            while (r < end) {
                this.trainOn(id, pool[(r / 40) % P], walk, r, 40);
                r += 40;
                if (_allPool(id, pool)) {
                    ok = true;
                    break;
                }
            }
        }
        races = r;
    }

    function test_curriculum_m4c() public {
        for (uint8 s = 30; s <= 32; s++) {
            uint256[] memory poolC = _buildPool10();
            uint256 idC = 73_000 + s;
            (bool okC, uint32 rC, uint8 imC) = _runArmBudget(s, idC, poolC, 4800);
            _logArm("Cx2", s, idC, okC, rC, imC);
        }
        assertGt(uint256(3), 0, "apparatus");
    }

    function test_curriculum_m4b() public {
        for (uint8 s = 30; s <= 35; s++) {
            uint256[] memory poolC = _buildPool10();
            uint256 idC = 74_000 + s;
            (bool okC, uint32 rC, uint8 imC) = _runArm(s, idC, poolC);
            _logArm("C", s, idC, okC, rC, imC);
        }
        assertGt(uint256(6), 0, "apparatus");
    }

    function test_curriculum_m4() public {
        for (uint8 s = 30; s <= 35; s++) {
            // Arm A: baseline 6-ladder pool
            uint256[] memory poolA = _buildPool6();
            uint256 idA = 76_000 + s;
            (bool okA, uint32 rA, uint8 imA) = _runArm(s, idA, poolA);
            _logArm("A", s, idA, okA, rA, imA);

            // Arm B: M4-extended 8-track pool (6 ladders + 2 line-spread)
            uint256[] memory poolB = _buildPool8();
            uint256 idB = 75_000 + s;
            (bool okB, uint32 rB, uint8 imB) = _runArm(s, idB, poolB);
            _logArm("B", s, idB, okB, rB, imB);
        }
        assertGt(uint256(6), 0, "apparatus");
    }
}
