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
        uint8 w = 7;
        uint256 hSum = 4;
        uint8[] memory strides = new uint8[](nJ);
        for (uint256 j; j < nJ; j++) {
            uint8[3] memory opts = [uint8(5), 7, 9]; // odd = speed-2 parity
            strides[j] = opts[(rnd >> (j * 4)) % 3];
            hSum += strides[j];
        }
        uint8 h = uint8(hSum);
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) {
            t[i] = bytes1(uint8(0x01));
        }
        _set(t, w, 3, 1, 0x18);
        uint256 R = 2;
        for (uint256 j; j < nJ; j++) {
            uint256 S = strides[j];
            _set(t, w, 3, R, 0x10);
            bool fastLeft = (rnd >> (100 + j)) & 1 == 1;
            (uint256 fx, uint256 sx) = fastLeft ? (uint256(2), uint256(4)) : (uint256(4), uint256(2));
            for (uint256 r = R; r <= R + S - 2; r++) {
                _set(t, w, fx, r, 0x20); // fast lane (sub-boost speed 2)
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
