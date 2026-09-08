// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// PRODUCT RACE SIMULATION — research harness, not a regression test.
//
// THE PRODUCT QUESTION (owner 2026-09-04): forget adversarial
// discriminators — can one trained brain, FROZEN, autonomously handle
// complex races it has NEVER SEEN? That is what players experience: train
// your pet once, then race it on new content without retraining. This has
// never been measured on the beaten substrate.
//
// Protocol (deliberately light — ONE process, sequential):
//   - Complex-track family: 6-8 junction varied-stride speed ladders with
//     pseudo-random fast-side patterns and stride mixes (the same idioms
//     the engine ships: sub-boost speed textures, corridor junctions).
//   - NN pet: the shipped GRR recipe (Q8.8, calm alpha, gated rungs,
//     re-imprint) trained on rookie -> 1J -> 3J -> one 8J track. FROZEN.
//   - Tabular pet: probe-frozen best protocol (OPT-G) on the same 8J
//     training track. FROZEN.
//   - Both race FIVE UNSEEN complex tracks (different patterns/strides).
//     Eval at production nerves (eps 4), mean of 8, DNF=100.
// Readout per unseen track: NN vs TABULAR frozen means. The product bar:
// finishing reliably and competitively on all five — "autonomous in new
// content" at the level the game needs.
//
// Run: FOUNDRY_PROFILE=sims forge test --match-test test_product_autonomy -vv

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {TrackData} from "../script/TrackData.sol";

contract ProductRaceSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256 rookie;
    uint256 uno;
    uint256 mini;
    uint256 trainT; // the one complex track pets train on
    uint256[5] unseen; // never trained on, by either pet

    uint8 constant SEEDS = 5;

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        rookie = tm.addTrack(w, h, tiles);
        uno = _buildLadder(1, 0xA1);
        mini = _buildLadder(3, 0xB2);
        trainT = _buildLadder(8, 0xC3);
        unseen[0] = _buildLadder(6, 0x11);
        unseen[1] = _buildLadder(7, 0x22);
        unseen[2] = _buildLadder(8, 0x33);
        unseen[3] = _buildLadder(8, 0x44);
        unseen[4] = _buildLadder(7, 0x55);
    }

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

    // ---- training / eval ---------------------------------------------------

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

    /// The shipped GRR recipe, one attempt: gated rungs; screens on slow
    /// start; returns whether the pet graduated (finishes trainT).
    function nnRecipe(uint256 id, uint32 base) external returns (bool ok) {
        uint32 r = this.trainUntil(id, rookie, base, 0, 240);
        r = this.trainUntil(id, uno, base, r, 240);
        if (r > 440 || !this.allFinish(id, uno)) return false;
        r = this.trainUntil(id, mini, base, r, 800);
        if (!this.allFinish(id, mini)) return false;
        r = this.trainUntil(id, trainT, base, r, 1600);
        return this.allFinish(id, trainT);
    }

    /// Tabular best protocol: probe-and-freeze directly on trainT.
    function tabRecipe(uint256 id, uint32 base) external returns (bool ok) {
        uint32 r;
        while (r < 2000) {
            this.trainOn(id, trainT, base, r, 40);
            r += 40;
            if (this.allFinish(id, trainT)) return true;
        }
        return false;
    }

    /// Coverage hypothesis: the NN's transfer failure is unseen local
    /// patterns (confident-wrong extrapolation), so DIVERSITY-train the
    /// final rung — rotate three complex tracks (trainBatch's own tier
    /// rotation) — and re-test frozen transfer on the same five unseen.
    function test_product_diverse() public {
        uint256 t2 = _buildLadder(8, 0xD4);
        uint256 t3 = _buildLadder(7, 0xE5);
        for (uint8 s = 0; s < SEEDS; s++) {
            uint32 base = 11_000 + uint32(s) * 7919;
            uint256 id = 96_500 + s;
            bool ok;
            for (uint8 im; im < 4 && !ok; im++) {
                engine.setBrainKind(id, 2, base + uint32(im) * 101);
                uint32 walk = base + uint32(im) * 1_000_003;
                uint32 r = this.trainUntil(id, rookie, walk, 0, 240);
                r = this.trainUntil(id, uno, walk, r, 240);
                if (r > 440 || !this.allFinish(id, uno)) continue;
                r = this.trainUntil(id, mini, walk, r, 800);
                if (!this.allFinish(id, mini)) continue;
                // final rung: ROTATED complex tracks, gate = all three finish
                uint32 end = r + 2400;
                while (r < end) {
                    uint256 trk = (r / 40) % 3 == 0 ? trainT : ((r / 40) % 3 == 1 ? t2 : t3);
                    this.trainOn(id, trk, walk, r, 40);
                    r += 40;
                    if (
                        this.allFinish(id, trainT) && this.allFinish(id, t2)
                            && this.allFinish(id, t3)
                    ) {
                        ok = true;
                        break;
                    }
                }
            }
            console2.log("DIV seed graduated", s, ok);
            for (uint256 u; u < 5; u++) {
                uint32 mn = ok ? this.meanX10(id, unseen[u]) : 1000;
                console2.log("  DIV unseen track nn", u, mn);
            }
        }
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    /// Dose-response on training-distribution breadth (owner NN-first
    /// 2026-09-04): the 3-track rotation failed transfer; finding #16 says
    /// coverage is a monotone trendline. Same protocol as
    /// test_product_diverse, only the final-rung pool grows: P generated
    /// complex tracks, rotate one per 40-race block, gate on 3 sentinels
    /// (first/middle/last), frozen eval on the SAME 5 unseen tracks.
    /// Points: P=3 (measured, 0-transfer) -> P=6 -> P=12.
    function _poolRun(uint8 P, uint256 idBase) internal {
        _poolRunX(P, idBase, SEEDS, 2400, false);
    }

    /// Parameterized pool run: nSeeds independent pets, final-rung budget,
    /// and gate strictness (3 sentinels vs ALL pool tracks). The strict
    /// gate tests whether sentinel graduation freezes under-trained brains.
    function _poolRunX(uint8 P, uint256 idBase, uint8 nSeeds, uint32 budget, bool gateAll)
        internal
    {
        uint256[] memory pool = new uint256[](P);
        for (uint256 i; i < P; i++) {
            pool[i] = _buildLadder(uint8(6 + (i % 3)), uint8(0x60 + i * 7));
        }
        for (uint8 s = 0; s < nSeeds; s++) {
            uint32 base = 11_000 + uint32(s) * 7919;
            uint256 id = idBase + s;
            bool ok;
            for (uint8 im; im < 4 && !ok; im++) {
                engine.setBrainKind(id, 2, base + uint32(im) * 101);
                uint32 walk = base + uint32(im) * 1_000_003;
                uint32 r = this.trainUntil(id, rookie, walk, 0, 240);
                r = this.trainUntil(id, uno, walk, r, 240);
                if (r > 440 || !this.allFinish(id, uno)) continue;
                r = this.trainUntil(id, mini, walk, r, 800);
                if (!this.allFinish(id, mini)) continue;
                uint32 end = r + budget;
                while (r < end) {
                    this.trainOn(id, pool[(r / 40) % P], walk, r, 40);
                    r += 40;
                    if (gateAll ? _allPool(id, pool) : _sentinels(id, pool, P)) {
                        ok = true;
                        break;
                    }
                }
            }
            console2.log("POOL seed graduated", s, ok);
            for (uint256 u; u < 5; u++) {
                uint32 mn = ok ? this.meanX10(id, unseen[u]) : 1000;
                console2.log("  POOL unseen track nn", u, mn);
            }
        }
    }

    function _sentinels(uint256 id, uint256[] memory pool, uint8 P) internal returns (bool) {
        return this.allFinish(id, pool[0]) && this.allFinish(id, pool[P / 2])
            && this.allFinish(id, pool[P - 1]);
    }

    function _allPool(uint256 id, uint256[] memory pool) internal returns (bool) {
        for (uint256 i; i < pool.length; i++) {
            if (!this.allFinish(id, pool[i])) return false;
        }
        return true;
    }

    function test_product_pool6() public {
        _poolRun(6, 94_000);
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    function test_product_pool12() public {
        _poolRun(12, 93_000);
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    /// Arising rate at P=6: 20 seeds, same protocol as pool6.
    function test_pool6_arising() public {
        _poolRunX(6, 92_000, 20, 2400, false);
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    /// P=12 with budget scaled to match P=6 per-track exposure (400/track).
    function test_pool12_budget() public {
        _poolRunX(12, 91_000, 5, 4800, false);
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    /// P=6 strict gate: freeze only when ALL SIX pool tracks finish.
    function test_pool6_gateall() public {
        _poolRunX(6, 90_000, 5, 2400, true);
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    /// THE PRODUCT RECIPE (owner NN-first): generalization-gated
    /// graduation. Strong transfer arises ~10-20%/imprint (measured:
    /// arising 2/20, gateall 1/5); make it selectable — after the all-pool
    /// gate, PROBE on two held-out generated tracks the pet never trained
    /// on; accept only in the strong band (mean <= 650), else re-imprint.
    /// Readout: pets accepted, imprints used, frozen means on the 5 unseen.
    function _recipeRun(uint8 nPets, uint32 seedOff, uint256 idBase) internal {
        uint8 P = 6;
        uint256[] memory pool = new uint256[](P);
        for (uint256 i; i < P; i++) {
            pool[i] = _buildLadder(uint8(6 + (i % 3)), uint8(0x60 + i * 7));
        }
        uint256 p1 = _buildLadder(7, 0xF0);
        uint256 p2 = _buildLadder(8, 0xF7);
        for (uint8 s = 0; s < nPets; s++) {
            uint32 base = 11_000 + (seedOff + uint32(s)) * 7919;
            uint256 id = idBase + s;
            bool accepted;
            uint8 used;
            for (uint8 im; im < 8 && !accepted; im++) {
                used = im + 1;
                engine.setBrainKind(id, 2, base + uint32(im) * 101);
                uint32 walk = base + uint32(im) * 1_000_003;
                uint32 r = this.trainUntil(id, rookie, walk, 0, 240);
                r = this.trainUntil(id, uno, walk, r, 240);
                if (r > 440 || !this.allFinish(id, uno)) continue;
                r = this.trainUntil(id, mini, walk, r, 800);
                if (!this.allFinish(id, mini)) continue;
                uint32 end = r + 2400;
                bool ok;
                while (r < end) {
                    this.trainOn(id, pool[(r / 40) % P], walk, r, 40);
                    r += 40;
                    if (_allPool(id, pool)) {
                        ok = true;
                        break;
                    }
                }
                if (!ok) continue;
                // transfer probe: held-out tracks, strong band only
                accepted = this.meanX10(id, p1) <= 650 && this.meanX10(id, p2) <= 650;
            }
            console2.log("RECIPE pet accepted/imprints", s, accepted, used);
            for (uint256 u; u < 5; u++) {
                uint32 mn = accepted ? this.meanX10(id, unseen[u]) : 1000;
                console2.log("  RECIPE unseen track nn", u, mn);
            }
        }
    }

    /// Salt for on-the-fly training tracks, skipping every (nJ,salt) pair
    /// used by eval/probe/rung tracks so training never sees them.
    function _freshSalt(uint256 k) internal pure returns (uint8 s) {
        s = uint8((k * 7 + 3) % 256);
        while (
            s == 0x11 || s == 0x22 || s == 0x33 || s == 0x44 || s == 0x55 || s == 0xA1
                || s == 0xB2 || s == 0xC3 || s == 0xF0 || s == 0xF7 || s == 0xEA
        ) {
            s++;
        }
    }

    /// INFINITE-TRACK training: a FRESH generated track every 40-race
    /// block — nothing repeats, so memorization is impossible and only an
    /// abstract junction-reading policy survives. The graduation gate IS
    /// the generalization probe: allFinish on 3 fixed never-trained
    /// tracks. Frozen eval on the same 5 unseen.
    function test_pool_infinite() public {
        uint256[3] memory probe =
            [_buildLadder(6, 0xEA), _buildLadder(7, 0xF0), _buildLadder(8, 0xF7)];
        for (uint8 s = 0; s < SEEDS; s++) {
            uint32 base = 11_000 + (60 + uint32(s)) * 7919;
            uint256 id = 87_000 + s;
            bool ok;
            for (uint8 im; im < 4 && !ok; im++) {
                engine.setBrainKind(id, 2, base + uint32(im) * 101);
                uint32 walk = base + uint32(im) * 1_000_003;
                uint32 r = this.trainUntil(id, rookie, walk, 0, 240);
                r = this.trainUntil(id, uno, walk, r, 240);
                if (r > 440 || !this.allFinish(id, uno)) continue;
                r = this.trainUntil(id, mini, walk, r, 800);
                if (!this.allFinish(id, mini)) continue;
                uint32 end = r + 3200;
                while (r < end) {
                    uint256 k = uint256(im) * 1000 + r / 40;
                    uint256 trk = _buildLadder(uint8(6 + (k % 3)), _freshSalt(k));
                    this.trainOn(id, trk, walk, r, 40);
                    r += 40;
                    if (
                        this.allFinish(id, probe[0]) && this.allFinish(id, probe[1])
                            && this.allFinish(id, probe[2])
                    ) {
                        ok = true;
                        break;
                    }
                }
            }
            console2.log("INF seed graduated", s, ok);
            for (uint256 u; u < 5; u++) {
                uint32 mn = ok ? this.meanX10(id, unseen[u]) : 1000;
                console2.log("  INF unseen track nn", u, mn);
            }
        }
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    // ---- genesis-brain experiments (owner ruling 2026-09-04: run the ----
    // ---- init lottery in the FACTORY, give every player a certified  ----
    // ---- generalizer clone, let them train it in their own worlds)   ----

    /// Deterministic single-seed replay of the _poolRunX protocol —
    /// recreates a historical certified generalizer exactly (same id,
    /// same base/walk, same track build order).
    function _replaySeed(uint8 s, uint256 id, uint256[] memory pool, bool gateAll)
        internal
        returns (bool ok)
    {
        uint8 P = uint8(pool.length);
        uint32 base = 11_000 + uint32(s) * 7919;
        for (uint8 im; im < 4 && !ok; im++) {
            engine.setBrainKind(id, 2, base + uint32(im) * 101);
            uint32 walk = base + uint32(im) * 1_000_003;
            uint32 r = this.trainUntil(id, rookie, walk, 0, 240);
            r = this.trainUntil(id, uno, walk, r, 240);
            if (r > 440 || !this.allFinish(id, uno)) continue;
            r = this.trainUntil(id, mini, walk, r, 800);
            if (!this.allFinish(id, mini)) continue;
            uint32 end = r + 2400;
            while (r < end) {
                this.trainOn(id, pool[(r / 40) % P], walk, r, 40);
                r += 40;
                if (gateAll ? _allPool(id, pool) : _sentinels(id, pool, P)) {
                    ok = true;
                    break;
                }
            }
        }
    }

    function _buildPool6() internal returns (uint256[] memory pool) {
        pool = new uint256[](6);
        for (uint256 i; i < 6; i++) {
            pool[i] = _buildLadder(uint8(6 + (i % 3)), uint8(0x60 + i * 7));
        }
    }

    function _evalUnseen(string memory tag, uint256 id) internal {
        for (uint256 u; u < 5; u++) {
            console2.log(tag, u, this.meanX10(id, unseen[u]));
        }
    }

    /// BREED-FROM-CERTIFIED: cross the two known certified generalizers
    /// (gateall star s3 x arising star s18); 12 children — 6 pure
    /// crossover, 6 with 15% mutation — each FROZEN on the 5 unseen.
    /// Baseline to beat: ~1-3% strong per fresh imprint.
    function test_genesis_breed() public {
        uint256[] memory pool = _buildPool6();
        bool okA = _replaySeed(3, 90_003, pool, true);
        bool okB = _replaySeed(18, 92_018, pool, false);
        console2.log("BREED parents recreated", okA, okB);
        _evalUnseen("  BREED parentA unseen", 90_003);
        _evalUnseen("  BREED parentB unseen", 92_018);
        for (uint256 c; c < 12; c++) {
            uint256 childId = 86_000 + c;
            uint8 mut = c < 6 ? 0 : 15;
            engine.setBrainKind(childId, 2, uint32(500 + c));
            engine.breedBrains(90_003, 92_018, childId, uint32(42_000 + c * 577), mut, 100);
            console2.log("BREED child/mutatePct", c, mut);
            _evalUnseen("  BREED child unseen", childId);
        }
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    /// RETRAIN-SURVIVAL: does a certified clone KEEP generalizing after
    /// its owner trains it on new content (finding #14 churn risk)?
    /// Arm 1: open training tap on 3 new world tracks, transfer re-probed
    /// at 80/320/800 cumulative races. Arm 2: probe-freeze guardrail
    /// (stop the moment all 3 worlds pass) — the trainBatch default.
    function test_genesis_retrain() public {
        uint256[] memory pool = _buildPool6();
        bool okA = _replaySeed(3, 90_003, pool, true);
        console2.log("RETRAIN parent recreated", okA);
        uint256[3] memory world =
            [_buildLadder(7, 0x99), _buildLadder(6, 0xBB), _buildLadder(8, 0xDD)];
        // arm 1: open tap
        engine.setBrainKind(85_000, 2, 1);
        engine.breedBrains(90_003, 90_003, 85_000, 7, 0, 100); // exact clone
        _evalUnseen("RETRAIN clone baseline unseen", 85_000);
        uint32 r;
        uint32[3] memory marks = [uint32(80), 320, 800];
        for (uint256 m; m < 3; m++) {
            while (r < marks[m]) {
                this.trainOn(85_000, world[(r / 40) % 3], 55_555, r, 40);
                r += 40;
            }
            console2.log("RETRAIN open-tap races", r);
            _evalUnseen("  RETRAIN open-tap unseen", 85_000);
            for (uint256 w; w < 3; w++) {
                console2.log("  RETRAIN open-tap world", w, this.meanX10(85_000, world[w]));
            }
        }
        // arm 2: probe-freeze guardrail
        engine.setBrainKind(85_001, 2, 1);
        engine.breedBrains(90_003, 90_003, 85_001, 7, 0, 100);
        uint32 r2;
        bool froze;
        while (r2 < 800) {
            this.trainOn(85_001, world[(r2 / 40) % 3], 55_555, r2, 40);
            r2 += 40;
            if (
                this.allFinish(85_001, world[0]) && this.allFinish(85_001, world[1])
                    && this.allFinish(85_001, world[2])
            ) {
                froze = true;
                break;
            }
        }
        console2.log("RETRAIN guardrail froze at races", r2, froze);
        _evalUnseen("  RETRAIN guardrail unseen", 85_001);
        for (uint256 w; w < 3; w++) {
            console2.log("  RETRAIN guardrail world", w, this.meanX10(85_001, world[w]));
        }
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    /// Gentle fine-tune: fixed low exploration (no 90% restart), caller
    /// alpha — the regime a sane tutor would sell for an adopted brain.
    function trainGentle(uint256 id, uint256 trk, uint32 seedBase, uint32 s0, uint32 n, uint32 alpha)
        external
    {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 s = s0; s < s0 + n; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            cfg.epsPct = 15;
            cfg.raceEps = new uint8[](0);
            cfg.seed = seedBase + s * 137;
            cfg.alphaPpm = alpha;
            cfg.nnExtInputs = true;
            engine.runRace(address(this), ids, trk, cfg);
        }
    }

    /// RETRAIN-SURVIVAL round 2: the open tap (eps-90 restart) destroyed a
    /// certified clone in 80 races. Does a GENTLE regime (eps 15 fixed)
    /// let a player improve on new worlds WITHOUT losing generalization?
    /// Arm A: gentle @ alpha 6250 (shipped NN alpha). Arm B: gentle @
    /// alpha 1562 (quarter). Checkpoints 80/320/800 cumulative races.
    function test_genesis_gentle() public {
        uint256[] memory pool = _buildPool6();
        bool okA = _replaySeed(3, 90_003, pool, true);
        console2.log("GENTLE parent recreated", okA);
        uint256[3] memory world =
            [_buildLadder(7, 0x99), _buildLadder(6, 0xBB), _buildLadder(8, 0xDD)];
        uint32[2] memory alphas = [uint32(6250), 1562];
        for (uint256 a; a < 2; a++) {
            uint256 id = 84_000 + a;
            engine.setBrainKind(id, 2, 1);
            engine.breedBrains(90_003, 90_003, id, 7, 0, 100);
            console2.log("GENTLE arm alpha", alphas[a]);
            _evalUnseen("  GENTLE baseline unseen", id);
            uint32 r;
            uint32[3] memory marks = [uint32(80), 320, 800];
            for (uint256 m; m < 3; m++) {
                while (r < marks[m]) {
                    this.trainGentle(id, world[(r / 40) % 3], 55_555, r, 40, alphas[a]);
                    r += 40;
                }
                console2.log("  GENTLE races", r);
                _evalUnseen("    GENTLE unseen", id);
                for (uint256 w; w < 3; w++) {
                    console2.log("    GENTLE world", w, this.meanX10(id, world[w]));
                }
            }
        }
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    /// LIFELONG CURRICULUM (owner 2026-09-04: training is core to the
    /// game loop — don't love freezing). Hypothesis: what bricks brains
    /// is POST-CONVERGENCE DWELL, not continued training per se — the
    /// curriculum itself is continued training on a converged brain and
    /// it WORKS because trainUntil advances the instant a rung gates.
    /// Test: continue the certified star's curriculum onto 3 new worlds
    /// as gated rungs (advance on allFinish, zero dwell), transfer
    /// re-probed after each world. If transfer survives, dailies/worlds
    /// can escalate forever and freeze is only "between sessions".
    function test_genesis_lifelong() public {
        uint256[] memory pool = _buildPool6();
        bool okA = _replaySeed(3, 90_003, pool, true);
        console2.log("LIFE star recreated", okA);
        _evalUnseen("LIFE baseline unseen", 90_003);
        uint256[3] memory world =
            [_buildLadder(7, 0x99), _buildLadder(6, 0xBB), _buildLadder(8, 0xDD)];
        uint32 r = 1000; // deep in the eps schedule: floor 15, no restart
        for (uint256 w; w < 3; w++) {
            r = this.trainUntil(90_003, world[w], 55_555, r, 800);
            console2.log("LIFE world rung done", w, r, this.allFinish(90_003, world[w]));
            _evalUnseen("  LIFE unseen after rung", 90_003);
            for (uint256 v; v <= w; v++) {
                console2.log("  LIFE world retention", v, this.meanX10(90_003, world[v]));
            }
        }
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    /// REHEARSAL CONTINUATION: lifelong single-track rungs destroyed the
    /// star; but the star was MADE by 6-track rotation. Classic continual
    /// learning: interleave old material. World rungs trained 50/50 —
    /// alternate blocks of the new world and rotating old-pool rehearsal;
    /// gate = new world AND two pool spot-checks. Transfer re-probed
    /// after each world.
    function test_genesis_rehearsal() public {
        uint256[] memory pool = _buildPool6();
        bool okA = _replaySeed(3, 90_003, pool, true);
        console2.log("REH star recreated", okA);
        _evalUnseen("REH baseline unseen", 90_003);
        uint256[3] memory world =
            [_buildLadder(7, 0x99), _buildLadder(6, 0xBB), _buildLadder(8, 0xDD)];
        uint32 r = 1000;
        for (uint256 w; w < 3; w++) {
            uint32 end = r + 1200;
            bool ok;
            while (r < end) {
                uint256 blk = r / 40;
                uint256 trk = blk % 2 == 0 ? world[w] : pool[(blk / 2) % 6];
                this.trainOn(90_003, trk, 55_555, r, 40);
                r += 40;
                if (
                    this.allFinish(90_003, world[w]) && this.allFinish(90_003, pool[0])
                        && this.allFinish(90_003, pool[3])
                ) {
                    ok = true;
                    break;
                }
            }
            console2.log("REH world rung done", w, r, ok);
            _evalUnseen("  REH unseen after rung", 90_003);
            for (uint256 v; v <= w; v++) {
                console2.log("  REH world retention", v, this.meanX10(90_003, world[v]));
            }
        }
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    function trainHead(uint256 id, uint256 trk, uint32 seedBase, uint32 s0, uint32 n) external {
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
            cfg.alphaPpm = 6_250;
            cfg.nnExtInputs = true;
            cfg.nnTrainMask = 0x0F; // head-only (S2): the four movement columns
            engine.runRace(address(this), ids, trk, cfg);
        }
    }

    /// HEAD-ONLY CONTINUATION: every full-network TD regime destroys a
    /// converged star (open/gentle/rehearsal/no-dwell — finding #19).
    /// With W1 frozen, TD is linear on a fixed basis: the head can adapt
    /// (or at worst mangle recoverably) but features cannot be
    /// cannibalized. Same star, same 3 worlds, gated rungs, harshest
    /// (single-track, no rehearsal) protocol.
    function test_genesis_headonly() public {
        uint256[] memory pool = _buildPool6();
        bool okA = _replaySeed(3, 90_003, pool, true);
        console2.log("HEAD star recreated", okA);
        _evalUnseen("HEAD baseline unseen", 90_003);
        uint256[3] memory world =
            [_buildLadder(7, 0x99), _buildLadder(6, 0xBB), _buildLadder(8, 0xDD)];
        uint32 r = 1000;
        for (uint256 w; w < 3; w++) {
            uint32 end = r + 800;
            bool ok;
            while (r < end) {
                this.trainHead(90_003, world[w], 55_555, r, 40);
                r += 40;
                if (this.allFinish(90_003, world[w])) {
                    ok = true;
                    break;
                }
            }
            console2.log("HEAD world rung done", w, r, ok);
            _evalUnseen("  HEAD unseen after rung", 90_003);
            for (uint256 v; v <= w; v++) {
                console2.log("  HEAD world retention", v, this.meanX10(90_003, world[v]));
            }
        }
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    /// GENERATIONAL LOOP: individuals can't retrain post-convergence
    /// (findings #19: six regimes, six kills) — so the lineage learns
    /// instead. Bred newborns (inherited weights) are RAISED through the
    /// full youth curriculum (real training, eps-90 rookie onward, one
    /// life each, no re-imprint) and evaluated frozen on the 5 unseen.
    /// Bar: certified-strong at >> the ~1-3%/imprint fresh-init lottery.
    function test_genesis_generational() public {
        uint256[] memory pool = _buildPool6();
        bool okA = _replaySeed(3, 90_003, pool, true);
        bool okB = _replaySeed(18, 92_018, pool, false);
        console2.log("GEN parents recreated", okA, okB);
        for (uint256 c; c < 4; c++) {
            uint256 id = 83_000 + c;
            engine.setBrainKind(id, 2, uint32(700 + c));
            engine.breedBrains(90_003, 92_018, id, uint32(61_000 + c * 991), 15, 100);
            // raise: full curriculum, one life
            uint32 walk = 77_000 + uint32(c) * 7919;
            uint32 r = this.trainUntil(id, rookie, walk, 0, 240);
            r = this.trainUntil(id, uno, walk, r, 240);
            r = this.trainUntil(id, mini, walk, r, 800);
            uint32 end = r + 2400;
            bool ok;
            while (r < end) {
                this.trainOn(id, pool[(r / 40) % 6], walk, r, 40);
                r += 40;
                if (_allPool(id, pool)) {
                    ok = true;
                    break;
                }
            }
            console2.log("GEN newborn raised: child/races/graduated", c, r, ok);
            _evalUnseen("  GEN newborn unseen", id);
        }
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    /// EVOLUTION BRANCHING (owner 2026-09-04): asexual budding replaces
    /// two-parent pairing — "stake" a pet in a world, it pops out
    /// versions you train to conquer it. Mechanically self-breed:
    /// breedBrains(A, A, child, seed, 15, 100). Gates: (a) do
    /// self-branches inherit generalization frozen (2-parent rate was
    /// 4/12)? (b) do raised branches keep the bloodline 3-10x learning
    /// speed vs fresh inits on a NEW world curriculum?
    function test_evolution_branch() public {
        uint256[] memory pool = _buildPool6();
        bool okA = _replaySeed(3, 90_003, pool, true);
        console2.log("EVO star recreated", okA);
        // (a) 12 frozen branches — inheritance rate
        for (uint256 c; c < 12; c++) {
            uint256 id = 82_000 + c;
            engine.setBrainKind(id, 2, uint32(800 + c));
            engine.breedBrains(90_003, 90_003, id, uint32(63_000 + c * 991), 15, 100);
            console2.log("EVO branch", c);
            _evalUnseen("  EVO branch unseen", id);
        }
        // (b) raise 3 branches vs 3 fresh through a new-world curriculum
        uint256[3] memory world =
            [_buildLadder(7, 0x99), _buildLadder(6, 0xBB), _buildLadder(8, 0xDD)];
        for (uint256 k; k < 6; k++) {
            uint256 id = 82_100 + k;
            bool branch = k < 3;
            engine.setBrainKind(id, 2, uint32(900 + k));
            if (branch) {
                engine.breedBrains(90_003, 90_003, id, uint32(64_000 + k * 991), 15, 100);
            }
            uint32 walk = 88_000 + uint32(k) * 7919;
            uint32 r = this.trainUntil(id, rookie, walk, 0, 240);
            r = this.trainUntil(id, world[0], walk, r, 800);
            r = this.trainUntil(id, world[1], walk, r, 800);
            r = this.trainUntil(id, world[2], walk, r, 800);
            bool done = this.allFinish(id, world[0]) && this.allFinish(id, world[1])
                && this.allFinish(id, world[2]);
            console2.log("EVO raised branch?/races/conquered", branch, r, done);
        }
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    /// Branch mutatePct sweep (evolution-tree open question 1): frozen
    /// inheritance rate at mut 0 and 30 (mut 15 measured by
    /// test_evolution_branch's 12 branches). mut 0 = pure clone family
    /// (no divergence); 30 = heavy variation.
    function test_evolution_mut() public {
        uint256[] memory pool = _buildPool6();
        bool okA = _replaySeed(3, 90_003, pool, true);
        console2.log("MUT star recreated", okA);
        uint8[2] memory muts = [uint8(0), 30];
        for (uint256 m; m < 2; m++) {
            for (uint256 c; c < 8; c++) {
                uint256 id = 81_000 + m * 100 + c;
                engine.setBrainKind(id, 2, uint32(810 + c));
                engine.breedBrains(90_003, 90_003, id, uint32(65_000 + c * 991), muts[m], 100);
                console2.log("MUT branch mut/c", muts[m], c);
                _evalUnseen("  MUT branch unseen", id);
            }
        }
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    /// Depth-3 lineage (evolution-tree open question 3): does the
    /// bloodline raise-speed advantage persist branch-of-branch?
    /// gen1 star -> branch -> raise on world set A (conquer) -> branch
    /// THAT adult -> raise gen3 on world set B. Compare races-to-conquer
    /// gen2 vs gen3 vs a fresh init on set B.
    function test_evolution_depth() public {
        uint256[] memory pool = _buildPool6();
        bool okA = _replaySeed(3, 90_003, pool, true);
        console2.log("DEPTH star recreated", okA);
        uint256[3] memory wA = [_buildLadder(7, 0x99), _buildLadder(6, 0xBB), _buildLadder(8, 0xDD)];
        uint256[3] memory wB = [_buildLadder(6, 0xC5), _buildLadder(8, 0xD7), _buildLadder(7, 0xE1)];
        // gen2: branch of star, raised on set A
        engine.setBrainKind(80_000, 2, 901);
        engine.breedBrains(90_003, 90_003, 80_000, 66_001, 15, 100);
        uint32 r = this.trainUntil(80_000, rookie, 91_000, 0, 240);
        r = this.trainUntil(80_000, wA[0], 91_000, r, 800);
        r = this.trainUntil(80_000, wA[1], 91_000, r, 800);
        r = this.trainUntil(80_000, wA[2], 91_000, r, 800);
        bool g2 = this.allFinish(80_000, wA[0]) && this.allFinish(80_000, wA[1])
            && this.allFinish(80_000, wA[2]);
        console2.log("DEPTH gen2 races/conquered-A", r, g2);
        // gen3: branch of gen2 adult, raised on set B
        engine.setBrainKind(80_001, 2, 902);
        engine.breedBrains(80_000, 80_000, 80_001, 66_002, 15, 100);
        uint32 r3 = this.trainUntil(80_001, rookie, 92_000, 0, 240);
        r3 = this.trainUntil(80_001, wB[0], 92_000, r3, 800);
        r3 = this.trainUntil(80_001, wB[1], 92_000, r3, 800);
        r3 = this.trainUntil(80_001, wB[2], 92_000, r3, 800);
        bool g3 = this.allFinish(80_001, wB[0]) && this.allFinish(80_001, wB[1])
            && this.allFinish(80_001, wB[2]);
        console2.log("DEPTH gen3 races/conquered-B", r3, g3);
        // fresh baseline on set B
        engine.setBrainKind(80_002, 2, 903);
        uint32 rf = this.trainUntil(80_002, rookie, 93_000, 0, 240);
        rf = this.trainUntil(80_002, wB[0], 93_000, rf, 800);
        rf = this.trainUntil(80_002, wB[1], 93_000, rf, 800);
        rf = this.trainUntil(80_002, wB[2], 93_000, rf, 800);
        bool gf = this.allFinish(80_002, wB[0]) && this.allFinish(80_002, wB[1])
            && this.allFinish(80_002, wB[2]);
        console2.log("DEPTH fresh races/conquered-B", rf, gf);
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    /// Long-map eval: bigger tick budget, DNF sentinel scaled so a slow
    /// finish always beats a DNF on 100+ row tracks.
    function meanLong(uint256 id, uint256 trk) external returns (uint32 mx10) {
        uint32 total;
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 r = 0; r < 8; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](1);
            cfg.raceEps[0] = 4;
            cfg.maxTicks = 400;
            cfg.seed = 70_000 + r * 977;
            cfg.nnExtInputs = true;
            (, bool fin, uint16 steps) = engine.runRace(address(this), ids, trk, cfg);
            total += fin ? steps : 400;
        }
        mx10 = total * 10 / 8;
    }

    /// Wild-stride ladder: strides drawn from {5,7,9,11,13} — 11/13 are
    /// OUT OF DISTRIBUTION (training used only 5/7/9).
    function _buildWild(uint8 nJ, uint8 salt) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("wild", salt)));
        uint8[] memory strides = new uint8[](nJ);
        uint256 hSum = 4;
        for (uint256 j; j < nJ; j++) {
            uint8[5] memory opts = [uint8(5), 7, 9, 11, 13];
            strides[j] = opts[(rnd >> (j * 4)) % 5];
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

    /// LIMIT TEST 1 — MAP COMPLEXITY CEILING (task #13): where does a
    /// certified generalizer break? Escalate junction count far past
    /// training (10/12/16J) and go out-of-distribution on strides
    /// (11/13). Tabular star on the same maps = the graceful-degradation
    /// baseline. All frozen, meanLong eval.
    function test_limit_maps() public {
        uint256[] memory pool = _buildPool6();
        bool okA = _replaySeed(3, 90_003, pool, true);
        bool tabOk = this.tabRecipe(79_000, 11_000);
        console2.log("LIMIT stars nn/tab", okA, tabOk);
        uint256[5] memory maps = [
            _buildLadder(10, 0x21),
            _buildLadder(12, 0x2A),
            _buildLadder(16, 0x35),
            _buildWild(8, 0x3F),
            _buildWild(12, 0x49)
        ];
        string[5] memory tags = ["10J", "12J", "16J", "8J-wild", "12J-wild"];
        for (uint256 m; m < 5; m++) {
            console2.log("LIMIT map", tags[m]);
            console2.log("  LIMIT nn vs tab", this.meanLong(90_003, maps[m]), this.meanLong(79_000, maps[m]));
        }
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    /// GHOST BAR CALIBRATION (decision-free build input): generalizers
    /// (6 branches of the star) vs memorizers (3 fresh NN pets raised on
    /// ONE complex track) each race 6 FRESH ghost draws. The bar that
    /// separates the groups = the world Ghost's certification band.
    function test_ghost_bar() public {
        uint256[] memory pool = _buildPool6();
        bool okA = _replaySeed(3, 90_003, pool, true);
        console2.log("GHOSTBAR star recreated", okA);
        uint256[6] memory ghosts = [
            _buildLadder(6, 0x21),
            _buildLadder(7, 0x2A),
            _buildLadder(8, 0x35),
            _buildLadder(6, 0x3F),
            _buildLadder(7, 0x49),
            _buildLadder(8, 0x52)
        ];
        for (uint256 c; c < 6; c++) {
            uint256 id = 78_000 + c;
            engine.setBrainKind(id, 2, uint32(950 + c));
            engine.breedBrains(90_003, 90_003, id, uint32(67_000 + c * 991), 15, 100);
            console2.log("GHOSTBAR generalizer", c);
            for (uint256 g; g < 6; g++) {
                console2.log("  GHOSTBAR ghost mean", g, this.meanX10(id, ghosts[g]));
            }
        }
        for (uint256 k; k < 3; k++) {
            uint256 id = 78_100 + k;
            engine.setBrainKind(id, 2, uint32(960 + k));
            uint32 walk = 96_000 + uint32(k) * 7919;
            uint32 r = this.trainUntil(id, rookie, walk, 0, 240);
            r = this.trainUntil(id, uno, walk, r, 240);
            r = this.trainUntil(id, mini, walk, r, 800);
            r = this.trainUntil(id, trainT, walk, r, 1600);
            console2.log("GHOSTBAR memorizer trained", k, this.allFinish(id, trainT));
            for (uint256 g; g < 6; g++) {
                console2.log("  GHOSTBAR ghost mean", g, this.meanX10(id, ghosts[g]));
            }
        }
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    function test_recipe_a() public {
        _recipeRun(5, 40, 89_000);
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    function test_recipe_b() public {
        _recipeRun(5, 45, 88_000);
        assertGt(uint256(SEEDS), 0, "apparatus");
    }

    // ---- the product test --------------------------------------------------

    function test_product_autonomy() public {
        for (uint8 s = 0; s < SEEDS; s++) {
            uint32 base = 11_000 + uint32(s) * 7919;
            // NN pet with re-imprint (the product loop)
            uint256 nnId = 97_000 + s;
            bool nnOk;
            for (uint8 im; im < 4 && !nnOk; im++) {
                engine.setBrainKind(nnId, 2, base + uint32(im) * 101);
                nnOk = this.nnRecipe(nnId, base + uint32(im) * 1_000_003);
            }
            // tabular pet
            uint256 tabId = 98_000 + s;
            bool tabOk = this.tabRecipe(tabId, base);
            console2.log("PROD seed graduated nn/tab", s, nnOk, tabOk);
            // frozen, both race the five unseen tracks
            for (uint256 u; u < 5; u++) {
                uint32 mn = nnOk ? this.meanX10(nnId, unseen[u]) : 1000;
                uint32 mt = tabOk ? this.meanX10(tabId, unseen[u]) : 1000;
                console2.log("  PROD unseen track: nn vs tab", u, mn, mt);
            }
        }
        assertGt(uint256(SEEDS), 0, "apparatus");
    }
}
