// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// GHOST PASS-RULE SIM — research harness, not a regression test.
//
// Measures the HEAD-TO-HEAD certification rule of the Inverted Ghost's BRAIN and
// SCRIPTED ghosts (research/inverted-ghost.md §10): the bud must win >= k of the
// 8 head-to-head ghost-trial races (CommunityCampaign.GHOST_WINS_NEEDED) AND
// meet the world's bar, both cars at eps 4 (CampaignLib.ghostTrialCfg). It
// measured the pre-2026-09-28 rule (k = 6, CONTACT: Lane Blotto duels at every
// contention — test_seed*) and the rule it led to (k = 8, NO CONTACT —
// test_nc_seed*). It runs the finding-#32 GRIND
// protocol: four challenger ARMS x 5 seeds, each taking 40 full ghost trials
// (8 races, seeds base + r*977 exactly as CommunityCampaign._ghostRace) against
// every GHOST, and logs every race so the pass rate of ANY rule (k of N, bar or
// no bar) is read off the same data offline (scripts in the memo).
//
// World: the W1 ladder family (the geometry WorldCampaignSim / W5DeliverySim
// build: ROOKIE, 1J, 3J, six 6-8J ladders; the never-trained trial is the 7J
// ladder "0x21"), bar 650 / DNF 100 / 100 ticks (WorldCampaign's measured W1
// bar, finding #32). All brains TABULAR (W5DeliverySim's tabular star).
//
// ARMS (the challenger bud):
//   BLIND     untrained.
//   MEMORIZER trained ONLY on one non-trial rung (pool[2], 8J), 4800 races.
//   INTENDED  the W1 curriculum (W5DeliverySim._raiseTabularStar protocol:
//             rookie 360 / 1J 360 / 3J 1200 gated, then the 6-ladder pool
//             round-robin until all six finish, <= 3600; <= 2 imprints).
//   ORACLE    trained on the trial track itself, 2400 races.
// GHOSTS (frozen, never learn):
//   B0 BRAIN untrained (a frozen clone of a blank brain)
//   B1 BRAIN mid       (curriculum prelude + 400 pool races)
//   B2 BRAIN strong    (the full INTENDED protocol, its own walk: certified-strength)
//   B3 BRAIN oracle    (trained on the trial — what a poster who knows the trial can post)
//   B4 BRAIN strong, eps 0 (B2 with sharp nerves: the ghost-eps question)
//   S0 SCRIPTED BFS time-optimal path, no duel stream (default rotation)
//   S1 SCRIPTED mediocre: speed-1 shortest path (boost pads avoided), no stream
//   S2 SCRIPTED S0's path + ADVERSARIAL duel stream: split 5 (3,1,2) forever —
//      the best response to uniform play (+0.625/round), which is exactly how a
//      blank duel brain plays (see DUEL note)
//
// DUEL note (read from code, asserted below): the pets here never duel, and
// BrainStore.breedBrains copies the parents' duel brains (since 2026-09-28;
// before, ONLY the movement brain) — so every bud and every frozen clone
// starts with a BLANK duel brain, CommunityCampaign training is solo (no duels)
// and the ghost trial freezes both duel brains (noLearnMask 3). So a bud's duel
// play is uniform random forever. test_duel_exploit measures, on the pure duel
// library, how fast a LEARNING brain would exploit a fixed script stream (the
// counterfactual if duel brains were ever inherited/trained).
//
// Run: FOUNDRY_PROFILE=sims forge test --match-path test/GhostPassRuleSim.t.sol -vv
// Output lines:  "R|arm|seed|ghost|<hex>"  one byte triple per race, 320 races
// (40 attempts x 8, in attempt order): [score | 0x80 if bud ranked first,
// duels, duels the bud won];  "SOLO|arm|seed|<hex>" 320 solo score bytes.

import {Test, console2} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {WorldRegistry} from "../src/WorldRegistry.sol";
import {CampaignLib} from "../src/CampaignLib.sol";
import {QRulesV1Duel} from "../src/QRulesV1Duel.sol";
import {TrackData} from "../script/TrackData.sol";
import {ReplayLog} from "./ReplayLog.sol";

contract GhostPassRuleSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256 rookie;
    uint256 uno;
    uint256 mini;
    uint256[] pool;
    uint256 trial;

    uint16 constant DNF = 100;
    uint16 constant TICKS = 100;
    uint32 constant BAR = 650;
    uint32 constant ATTEMPTS = 40;
    uint256 constant NGHOSTS = 8;

    uint256[] ghosts;     // car ids, index = ghost number above
    /// test_nc_seed* (THE LIVE RULE since 2026-09-28): the ghost is a true
    /// non-colliding "ghost car" — noContactTiles = 255 disables contention
    /// everywhere on tracks with par < 255 (D15 no-contact widened to the whole
    /// track): no duels, no blocking. Lines prefixed "NC". test_seed* = the
    /// pre-change CONTACT rule (Lane Blotto duels at every contention), "R".
    bool noContact;
    uint8[] ghostEps;     // raceEps for the ghost side

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setCaller(address(this), true);
        engine.setGame(address(this));
        (uint8 w, uint8 h, bytes memory tiles) = TrackData.ROOKIE();
        rookie = tm.addTrack(w, h, tiles);
        uno = _buildLadder(1, 0xA1);
        mini = _buildLadder(3, 0xB2);
        pool = new uint256[](6);
        for (uint256 i; i < 6; i++) pool[i] = _buildLadder(uint8(6 + (i % 3)), uint8(0x60 + i * 7));
        trial = _buildLadder(7, 0x21);
    }

    // ------------------------------------------------------------ geometry
    function _set(bytes memory t, uint256 w, uint256 x, uint256 y, uint8 b) internal pure {
        t[y * w + x] = bytes1(b);
    }

    /// byte-identical to WorldCampaignSim / W5DeliverySim's generator
    function _buildLadder(uint8 nJ, uint8 salt) internal returns (uint256 id) {
        uint256 rnd = uint256(keccak256(abi.encodePacked("track", salt)));
        uint8[] memory strides = new uint8[](nJ);
        uint256 hSum = 4;
        for (uint256 j; j < nJ; j++) {
            strides[j] = uint8(5 + 2 * ((rnd >> (j * 4)) % 3));
            hSum += strides[j];
        }
        uint8 w = 7;
        uint8 h = uint8(hSum);
        bytes memory t = new bytes(uint256(w) * uint256(h));
        for (uint256 i; i < t.length; i++) t[i] = bytes1(uint8(0x01));
        _set(t, w, 3, 1, 0x18);
        uint256 R = 2;
        for (uint256 j; j < nJ; j++) {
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

    // ------------------------------------------------------------ training
    function _none() internal pure returns (WorldRegistry.ModeSpec memory m) {}

    function trainOn(uint256 car, uint256 trk, uint32 walk, uint32 from, uint32 n) external {
        uint256[] memory ids = new uint256[](1);
        ids[0] = car;
        WorldRegistry.ModeSpec memory m;
        for (uint32 i; i < n; i++) {
            engine.runRace(address(this), ids, trk, CampaignLib.trainCfg(from + i, walk, 0, m));
        }
    }

    function soloMean(uint256 car, uint256 trk, uint32 base) public returns (uint32 mx10) {
        uint256[] memory ids = new uint256[](1);
        ids[0] = car;
        uint32 total;
        for (uint32 r; r < 8; r++) {
            (, bool fin, uint16 steps) =
                engine.runRace(address(this), ids, trk, CampaignLib.trialCfg(TICKS, 0, base + r * 977, _none()));
            total += fin ? steps : DNF;
        }
        mx10 = total * 10 / 8;
    }

    function allFinish(uint256 car, uint256 trk) public returns (bool) {
        return soloMean(car, trk, 70_000) < 1000;
    }

    function trainUntil(uint256 car, uint256 trk, uint32 walk, uint32 r0, uint32 cap) public returns (uint32 r) {
        r = r0;
        uint32 end = r0 + cap;
        while (r < end) {
            this.trainOn(car, trk, walk, r, 40);
            r += 40;
            if (allFinish(car, trk)) break;
        }
    }

    function _allPool(uint256 car) internal returns (bool) {
        for (uint256 i; i < pool.length; i++) if (!allFinish(car, pool[i])) return false;
        return true;
    }

    /// W5DeliverySim._raiseTabularStar (<= 2 imprints to bound cost). Returns
    /// whether the all-pool gate was reached (logged; the brain is used either way).
    function raiseIntended(uint256 car, uint32 base) public returns (bool ok, uint32 r) {
        engine.setBrainKind(car, 0, base);
        for (uint8 im; im < 2 && !ok; im++) {
            uint32 walk = base + uint32(im) * 1_000_003;
            r = trainUntil(car, rookie, walk, r, 360);
            r = trainUntil(car, uno, walk, r, 360);
            r = trainUntil(car, mini, walk, r, 1200);
            uint32 end = r + 3600;
            while (r < end) {
                this.trainOn(car, pool[(r / 40) % 6], walk, r, 40);
                r += 40;
                if (_allPool(car)) {
                    ok = true;
                    break;
                }
            }
        }
    }

    function raiseMid(uint256 car, uint32 walk) public {
        engine.setBrainKind(car, 0, walk);
        uint32 r = trainUntil(car, rookie, walk, 0, 360);
        r = trainUntil(car, uno, walk, r, 360);
        r = trainUntil(car, mini, walk, r, 1200);
        for (uint32 i; i < 10; i++) {
            this.trainOn(car, pool[i % 6], walk, r, 40);
            r += 40;
        }
    }

    function raiseOn(uint256 car, uint256 trk, uint32 walk, uint32 n) public {
        engine.setBrainKind(car, 0, walk);
        for (uint32 r; r < n; r += 40) this.trainOn(car, trk, walk, r, 40);
    }

    // ------------------------------------------------------------ scripts
    /// Time-optimal (BFS over ticks) action script from the start to the
    /// finish, moving `speed(current tile)` cells per action (the engine's
    /// calcNewPos: only the destination is checked). avoidBoost treats boost
    /// pads (speed >= 2) as walls -> the speed-1 (par) path.
    function bfsScript(uint256 trk, bool avoidBoost) public view returns (bytes memory script) {
        (uint8 w, uint8 h,, bytes memory t,, bytes memory starts) = tm.getTrack(trk);
        uint256 n = uint256(w) * h;
        int256[] memory prev = new int256[](n);
        uint8[] memory act = new uint8[](n);
        for (uint256 i; i < n; i++) prev[i] = -1;
        uint256[] memory q = new uint256[](n);
        uint256 s0 = uint256(uint8(starts[1])) * w + uint8(starts[0]);
        prev[s0] = int256(s0);
        uint256 qh;
        uint256 qt;
        q[qt++] = s0;
        uint256 goal = type(uint256).max;
        while (qh < qt) {
            uint256 c = q[qh++];
            if (uint8(t[c]) == 0x14) {
                goal = c;
                break;
            }
            uint256 sp = uint8(t[c]) >> 4;
            if (sp == 0) sp = 1;
            for (uint8 d; d < 4; d++) {
                int256 x = int256(c % w);
                int256 y = int256(c / w);
                if (d == 0) y -= int256(sp);
                else if (d == 1) y += int256(sp);
                else if (d == 2) x -= int256(sp);
                else x += int256(sp);
                if (x < 0 || y < 0 || x >= int256(uint256(w)) || y >= int256(uint256(h))) continue;
                uint256 nc = uint256(y) * w + uint256(x);
                uint8 b = uint8(t[nc]);
                if (b == 0x01 || prev[nc] != -1) continue;
                if (avoidBoost && (b >> 4) >= 2) continue;
                prev[nc] = int256(c);
                act[nc] = d;
                q[qt++] = nc;
            }
        }
        require(goal != type(uint256).max, "no path");
        uint256 len;
        for (uint256 c = goal; c != s0; c = uint256(prev[c])) len++;
        script = new bytes(len);
        uint256 k = len;
        for (uint256 c = goal; c != s0; c = uint256(prev[c])) script[--k] = bytes1(act[c]);
    }

    function _rep(uint8 a, uint256 n) internal pure returns (bytes memory s) {
        s = new bytes(n);
        for (uint256 i; i < n; i++) s[i] = bytes1(a);
    }

    // ------------------------------------------------------------ ghosts
    function _clone(uint256 src, uint256 dst) internal {
        CampaignLib.cloneFrozen(engine, src, dst, uint32(dst));
    }

    function buildGhosts() public {
        delete ghosts;
        delete ghostEps;
        // B0 untrained
        engine.setBrainKind(0x9000, 0, 0x9000);
        _clone(0x9000, 0x9100);
        _addGhost(0x9100, 4);
        // B1 mid
        raiseMid(0x9001, 0x51_001);
        _clone(0x9001, 0x9101);
        _addGhost(0x9101, 4);
        // B2 strong (certified-strength curriculum brain)
        (bool ok, uint32 r) = raiseIntended(0x9002, 0x52_002);
        console2.log("GHOST B2 raised ok / races", ok, r);
        _clone(0x9002, 0x9102);
        _addGhost(0x9102, 4);
        // B3 oracle
        raiseOn(0x9003, trial, 0x53_003, 2400);
        _clone(0x9003, 0x9103);
        _addGhost(0x9103, 4);
        // B4 = B2 at eps 0
        _clone(0x9002, 0x9104);
        _addGhost(0x9104, 0);
        // scripted
        bytes memory opt = bfsScript(trial, false);
        bytes memory slow = bfsScript(trial, true);
        _addScripted(0x9105, opt, "S0 optimal");
        _addScripted(0x9106, slow, "S1 mediocre");
        _addScripted(0x9107, bytes.concat(opt, hex"ff", _rep(5, 128)), "S2 optimal+adv duel");
        for (uint256 g; g < 5; g++) {
            console2.log("GHOST solo mean (B0..B3,B4@eps4)", g, soloMean(ghosts[g], trial, 12_345));
        }
    }

    function _addGhost(uint256 id, uint8 eps) internal {
        ghosts.push(id);
        ghostEps.push(eps);
    }

    function _addScripted(uint256 id, bytes memory script, string memory label) internal {
        uint256 moves = script.length;
        for (uint256 i; i < script.length; i++) {
            if (uint8(script[i]) == 0xff) {
                moves = i;
                break;
            }
        }
        bytes memory mv = new bytes(moves);
        for (uint256 i; i < moves; i++) mv[i] = script[i];
        (bool legal, bool fin, uint16 ticks,) = engine.validateScript(trial, mv, CampaignLib.trialCfg(TICKS, 0, 0, _none()));
        console2.log(string.concat("GHOST ", label, " legal/finishes/ticks/moves"), legal && fin, ticks, moves);
        require(legal && fin, "script");
        engine.registerScriptedCar(id, script);
        _addGhost(id, 0);
    }

    // ------------------------------------------------------------ the trial
    function _cfg(uint32 seed, uint8 gEps) internal view returns (QRaceEngine.RaceCfg memory cfg) {
        cfg = CampaignLib.ghostTrialCfg(TICKS, false, seed, _none());
        cfg.raceEps[1] = gEps;
        // ghostTrialCfg is no-contact since 2026-09-28 (the result of this sim);
        // test_seed* re-measures the pre-change CONTACT rule explicitly.
        cfg.noContactTiles = noContact ? CampaignLib.GHOST_NO_CONTACT_TILES : 0;
    }

    /// 40 ghost trials of `bud` vs ghost g; returns 3 bytes per race.
    function grindVs(uint256 bud, uint256 g, uint32 salt) public returns (bytes memory out) {
        out = new bytes(ATTEMPTS * 8 * 3);
        uint256[] memory ids = new uint256[](2);
        ids[0] = bud;
        ids[1] = ghosts[g];
        uint256 k;
        for (uint32 a; a < ATTEMPTS; a++) {
            uint32 base = uint32(uint256(keccak256(abi.encodePacked("GPR", salt, g, a))));
            for (uint32 r; r < 8; r++) {
                uint32 seed;
                unchecked {
                    seed = base + r * 977;
                }
                vm.recordLogs();
                (uint8 rank, bool fin, uint16 steps) = engine.runRace(address(this), ids, trial, _cfg(seed, ghostEps[g]));
                (,,, bytes memory rps) = ReplayLog.last(vm.getRecordedLogs());
                uint256 sc = fin ? steps : DNF;
                out[k++] = bytes1(uint8(sc | (rank == 0 ? 0x80 : 0)));
                uint256 bw;
                for (uint256 e; e + 3 <= rps.length; e += 3) if (uint8(rps[e + 1]) & 0x7F == 0) bw++;
                out[k++] = bytes1(uint8(rps.length / 3));
                out[k++] = bytes1(uint8(bw));
            }
        }
    }

    function soloGrind(uint256 bud, uint32 salt) public returns (bytes memory out) {
        out = new bytes(ATTEMPTS * 8);
        uint256[] memory ids = new uint256[](1);
        ids[0] = bud;
        uint256 k;
        for (uint32 a; a < ATTEMPTS; a++) {
            uint32 base = uint32(uint256(keccak256(abi.encodePacked("GPS", salt, a))));
            for (uint32 r; r < 8; r++) {
                uint32 seed;
                unchecked {
                    seed = base + r * 977;
                }
                (, bool fin, uint16 steps) =
                    engine.runRace(address(this), ids, trial, CampaignLib.trialCfg(TICKS, 0, seed, _none()));
                out[k++] = bytes1(uint8(fin ? steps : DNF));
            }
        }
    }

    /// Raise arm `arm` for seed `s` into car `bud` (the bud id itself).
    function raiseArm(uint8 arm, uint256 s, uint256 bud) public {
        uint32 walk = uint32(0x6000_0000 + arm * 0x100_000 + s * 7919);
        if (arm == 0) {
            engine.setBrainKind(bud, 0, walk); // BLIND
        } else if (arm == 1) {
            raiseOn(bud, pool[2], walk, 4800); // MEMORIZER
        } else if (arm == 2) {
            (bool ok, uint32 r) = raiseIntended(bud, walk); // INTENDED
            console2.log("INTENDED raised ok / races / seed", ok, r, s);
        } else {
            raiseOn(bud, trial, walk, 2400); // ORACLE
        }
    }

    string[4] ARM = ["BLIND", "MEMORIZER", "INTENDED", "ORACLE"];

    function _runSeed(uint256 s) internal {
        buildGhosts();
        for (uint8 arm; arm < 4; arm++) {
            uint256 bud = uint256(keccak256(abi.encodePacked("GPR.bud", arm, s)));
            raiseArm(arm, s, bud);
            // DUEL note: the bud's duel brain is blank (never inherited, never trained solo)
            (uint256 rps, uint256[3] memory blot) = engine.brainStore().duelBrain(bud);
            require(rps == 0 && blot[0] == 0 && blot[1] == 0 && blot[2] == 0, "duel brain not blank");
            uint32 salt = uint32(arm * 1000 + s);
            console2.log(string.concat("SOLO|", ARM[arm], "|", vm.toString(s), "|", vm.toString(soloGrind(bud, salt))));
            for (uint256 g; g < NGHOSTS; g++) {
                bytes memory out = grindVs(bud, g, salt);
                console2.log(
                    string.concat(noContact ? "NC|" : "R|", ARM[arm], "|", vm.toString(s), "|", vm.toString(g), "|", vm.toString(out))
                );
            }
        }
    }

    function test_pilot_scripts() public {
        bytes memory opt = bfsScript(trial, false);
        bytes memory slow = bfsScript(trial, true);
        _addScripted(0x9105, opt, "S0 optimal");
        _addScripted(0x9106, slow, "S1 mediocre");
        (,, uint16 par,,,) = tm.getTrack(trial);
        console2.log("trial par", par);
    }

    function test_nc_seed0() public { noContact = true; _runSeed(0); }
    function test_nc_seed1() public { noContact = true; _runSeed(1); }
    function test_nc_seed2() public { noContact = true; _runSeed(2); }
    function test_nc_seed3() public { noContact = true; _runSeed(3); }
    function test_nc_seed4() public { noContact = true; _runSeed(4); }

    function test_seed0() public { _runSeed(0); }
    function test_seed1() public { _runSeed(1); }
    function test_seed2() public { _runSeed(2); }
    function test_seed3() public { _runSeed(3); }
    function test_seed4() public { _runSeed(4); }

    // ------------------------------------------------------------ duels
    /// How fast a LEARNING duel brain exploits a fixed scripted duel stream
    /// (the counterfactual — on the live IG path no bud duel brain learns).
    /// Pure QRulesV1Duel.duel, Lane Blotto, learner = side A (fresh, learning
    /// on), script = side B (SCRIPTED bit 39, per-round choice stream). One duel
    /// per "race" (the stream's round counter restarts each race, as in-engine).
    /// Streams: constant 5 (the adversarial S2), default rotation (k mod 8).
    /// Logs the learner's duel win rate per 25-duel window over 400 duels,
    /// x 5 learner seeds.
    function test_duel_exploit() public {
        for (uint256 mode; mode < 2; mode++) {
            for (uint32 ls; ls < 5; ls++) {
                uint256[7] memory ea;
                uint256[7] memory eb;
                ea[0] = 1;
                eb[0] = 2;
                string memory line = mode == 0 ? "EXPLOIT|const5|" : "EXPLOIT|rotate|";
                line = string.concat(line, vm.toString(ls), "|");
                uint256 w;
                for (uint32 d; d < 400; d++) {
                    uint256 stream;
                    for (uint256 r; r < 15; r++) stream |= ((mode == 0 ? 5 : r % 8) + 1) << (4 * r);
                    uint32 seed = uint32(uint256(keccak256(abi.encodePacked(ls, d))));
                    uint256 opts = 1 | (uint256(1) << 39) | (stream << 160) | (uint256(seed) << 40)
                        | (uint256(8) << 72) | (uint256(8) << 80);
                    (uint256 res, uint256[7] memory ea2,) = QRulesV1Duel.duel(ea, eb, opts);
                    ea = ea2;
                    if (res & 1 == 1) w++;
                    if ((d + 1) % 25 == 0) {
                        line = string.concat(line, vm.toString(w), ",");
                        w = 0;
                    }
                }
                console2.log(line);
            }
        }
        // the baseline: a BLANK (never-learning) brain vs each stream, 2000 duels
        for (uint256 mode; mode < 2; mode++) {
            uint256[7] memory ea;
            uint256[7] memory eb;
            ea[0] = 1;
            eb[0] = 2;
            uint256 w;
            for (uint32 d; d < 2000; d++) {
                uint256 stream;
                for (uint256 r; r < 15; r++) stream |= ((mode == 0 ? 5 : r % 8) + 1) << (4 * r);
                uint32 seed = uint32(uint256(keccak256(abi.encodePacked("blank", d))));
                uint256 opts = 1 | (uint256(1) << 36) | (uint256(1) << 39) | (stream << 160)
                    | (uint256(seed) << 40) | (uint256(8) << 72) | (uint256(8) << 80);
                (uint256 res,,) = QRulesV1Duel.duel(ea, eb, opts);
                if (res & 1 == 1) w++;
            }
            console2.log(mode == 0 ? "BLANK vs const5 wins of 2000" : "BLANK vs rotate wins of 2000", w);
        }
    }
}
