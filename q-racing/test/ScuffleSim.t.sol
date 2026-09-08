// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// SCUFFLE SIMULATION — research harness for D12 (opponent sense + paint),
// not a regression test.
//
// Problem (owner, 2026-08-29): single-start races are "less a race, more a
// scuffle" — both cars stack on one start cell, tick 1 forces an RPS duel,
// the loser eats +1 step, and on width-1 lines that duel IS the race between
// equal brains. Opponents are invisible to the observation, so a trailing car
// can neither see nor react to the leader.
//
// Experiment: MULTILANE track (single start, two parallel connected lanes —
// outer lane paint-marked, one step longer). Manufactured quality gap:
// fast car races at eps 4, slow car at eps 12 (the slow car hesitates and
// blocks). Duels with opponentSense OFF vs ON; the ON arm's brains get extra
// sparring episodes (2-car training with sense on) so the flag-5 rows are
// actually learned — sense without sparring leaves them unseen.
//
// Pre-registered predictions (BEFORE first run):
//  P1 solo parity: minGreedy on MULTILANE is 10 (par) for converged brains in
//     both modes — sense only matters when another car is adjacent.
//  P2 fast-vs-slow win rate rises with sense ON + sparring vs sense OFF
//     (pass: +8pp or more, n=200/pair pooled).
//  P3 RPS duels per race drop with sense ON + sparring (cars route around
//     instead of bumping); pass: mean duels/race falls by >=30%.
//  P4 overtakes (tick-1 duel loser finishes rank 0) become MORE common for
//     the fast car with sense ON when it lost the start.
//
// Run:  forge test --match-contract ScuffleSim -vv
// Output: parseable console lines  SOLO / DUELS / ARM

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {ReplayLog} from "./ReplayLog.sol";

contract ScuffleSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256 track;

    uint16 constant SOLO_BUDGET = 300;
    uint16 constant SPAR_BUDGET = 500;
    uint16 constant RACES = 100;

    function rows() internal pure returns (string[13] memory r) {
        r[0]  = "#############";
        r[1]  = "#############";
        r[2]  = "#############";
        r[3]  = "#############";
        r[4]  = "#############";
        r[5]  = "#S.........F#";
        r[6]  = "#ppppppppppF#";
        r[7]  = "#############";
        r[8]  = "#############";
        r[9]  = "#############";
        r[10] = "#############";
        r[11] = "#############";
        r[12] = "#############";
    }

    function buildTiles(string[13] memory r) internal pure returns (bytes memory tiles) {
        tiles = new bytes(13 * 13);
        for (uint256 y; y < 13; y++) {
            bytes memory b = bytes(r[y]);
            for (uint256 x; x < 13; x++) {
                bytes1 c = b[x];
                uint8 v;
                if (c == "#") v = 0x11;
                else if (c == ".") v = 0x10;
                else if (c == "S") v = 0x18;
                else if (c == "F") v = 0x14;
                else if (c == "g") v = 0x12;
                else if (c == "p") v = 0x00; // paint (D12)
                else revert("bad char");
                tiles[y * 13 + x] = bytes1(v);
            }
        }
    }

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        engine.setGame(address(this));
        track = tm.addTrack(13, 13, buildTiles(rows()));
    }

    // ---- phases (fresh memory frames) -------------------------------------

    function trainSolo(uint256 id, uint32 seedBase) external {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        for (uint32 s = 0; s < SOLO_BUDGET; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            uint256 drop = uint256(s) * 8 / 10;
            cfg.epsPct = uint8(drop >= 75 ? 15 : 90 - drop);
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            cfg.seed = seedBase + s * 137;
            cfg.alphaPpm = 100_000;
            engine.runRace(address(this), ids, track, cfg);
        }
    }

    /// 2-car training with opponent sense on: both cars learn flag-5 rows.
    function spar(uint256 a, uint256 b, uint32 seedBase) external {
        uint256[] memory ids = new uint256[](2);
        ids[0] = a;
        ids[1] = b;
        for (uint32 s = 0; s < SPAR_BUDGET; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            // decaying schedule 50 -> 10 so flag-5 rows converge, not just churn
            cfg.epsPct = uint8(50 - (uint256(s) * 40) / SPAR_BUDGET);
            cfg.decay = false;
            cfg.raceEps = new uint8[](0);
            cfg.seed = seedBase + s * 137;
            cfg.alphaPpm = 100_000;
            cfg.opponentSense = true;
            engine.runRace(address(this), ids, track, cfg);
        }
    }

    function soloGreedy(uint256 id) external returns (uint16 ming) {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        ming = 999;
        for (uint32 r = 0; r < 5; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = new uint8[](1);
            cfg.seed = 70_000 + r * 977;
            (, bool fin, uint16 steps) = engine.runRace(address(this), ids, track, cfg);
            if (fin && steps < ming) ming = steps;
        }
    }

    /// fast (eps 4) vs slow (eps 12), alternating car order. Returns pooled
    /// fast wins, total RPS duel entries, how often the fast car lost the
    /// tick-1 start scuffle, and how often it still won those races (the
    /// cleanest signal that sense enables recovery from a bad start).
    function duelSeries(uint256 fastId, uint256 slowId, bool sense, uint32 seedBase)
        external
        returns (uint16 fastWins, uint32 duelCount, uint16 fastLostStart, uint16 fastComebacks)
    {
        uint256[] memory ids = new uint256[](2);
        uint8[] memory eps = new uint8[](2);
        for (uint32 r = 0; r < RACES; r++) {
            bool fastFirst = r % 2 == 0;
            ids[0] = fastFirst ? fastId : slowId;
            ids[1] = fastFirst ? slowId : fastId;
            eps[0] = fastFirst ? 4 : 12;
            eps[1] = fastFirst ? 12 : 4;
            QRaceEngine.RaceCfg memory cfg;
            cfg.raceEps = eps;
            cfg.seed = seedBase + r * 7919;
            cfg.opponentSense = sense;
            vm.recordLogs();
            (uint8 rank,,) = engine.runRace(address(this), ids, track, cfg);
            if ((rank == 0) == fastFirst) fastWins++;
            (,,,,,, bytes memory rankIdx,,) = engine.getLastRace(address(this));
            (,, , bytes memory rps) = ReplayLog.last(vm.getRecordedLogs());
            duelCount += uint32(rps.length / 3);
            if (rps.length >= 3 && uint8(rps[0]) <= 1) {
                uint8 fastIdx = fastFirst ? 0 : 1;
                if (uint8(rps[2]) == fastIdx) {
                    fastLostStart++;
                    if (uint8(rankIdx[0]) == fastIdx) fastComebacks++;
                }
            }
        }
    }

    // ---- the experiment ---------------------------------------------------

    /// Cross-pair generalization (pre-registered 2026-08-29, follow-up tick):
    /// brains sparred within pair A duel brains from pair B they have never
    /// seen. Co-sparring could overfit to the partner; if so, cross-pair
    /// fast-wins collapse toward the sense-off baseline (65.7%).
    /// Pass: pooled cross-pair fastWins >= 75%.
    function test_crossPairGeneralization() public {
        uint256[2][2] memory pair; // [pairIdx][brainIdx]
        pair[0] = [uint256(9100), 9101];
        pair[1] = [uint256(9110), 9111];
        for (uint256 p; p < 2; p++) {
            for (uint256 i; i < 2; i++) {
                this.trainSolo(pair[p][i], uint32(uint256(keccak256(abi.encode("xpair", p, i)))));
            }
            this.spar(pair[p][0], pair[p][1], uint32(0x7A7A + p * 0x111));
        }
        uint16 wins;
        uint32 duels;
        uint16 races;
        for (uint256 a; a < 2; a++) {
            for (uint256 b; b < 2; b++) {
                // fast from pair 0 vs slow from pair 1, then roles swapped
                (uint16 w1, uint32 d1,,) =
                    this.duelSeries(pair[0][a], pair[1][b], true, uint32(0xCAFE + a * 7 + b * 13));
                (uint16 w2, uint32 d2,,) =
                    this.duelSeries(pair[1][a], pair[0][b], true, uint32(0xD00D + a * 7 + b * 13));
                wins += w1 + w2;
                duels += d1 + d2;
                races += RACES * 2;
            }
        }
        console2.log(string.concat(
            "XPAIR fastWins=", vm.toString(wins),
            "/", vm.toString(races),
            " duels=", vm.toString(duels)
        ));
    }

    /// Round-robin follow-up: does sparring DIVERSITY fix the cross-pair
    /// collapse (53.9% vs 87.7% within-pair)? 4 brains spar round-robin
    /// (3 partners x ~170 episodes each), then duel a HELD-OUT pair-sparred
    /// couple they have never seen. Pass: pooled fastWins >= 75%.
    function sparN(uint256 a, uint256 b, uint16 n, uint32 seedBase) external {
        uint256[] memory ids = new uint256[](2);
        ids[0] = a;
        ids[1] = b;
        for (uint32 s = 0; s < n; s++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            cfg.epsPct = uint8(50 - (uint256(s) * 40) / n);
            cfg.decay = false;
            cfg.raceEps = new uint8[](0);
            cfg.seed = seedBase + s * 137;
            cfg.alphaPpm = 100_000;
            cfg.opponentSense = true;
            engine.runRace(address(this), ids, track, cfg);
        }
    }

    function test_roundRobinGeneralization() public {
        uint256[4] memory rr = [uint256(9200), 9201, 9202, 9203];
        for (uint256 i; i < 4; i++) {
            this.trainSolo(rr[i], uint32(uint256(keccak256(abi.encode("rr", i)))));
        }
        // round-robin: every unordered pair spars 170 episodes
        uint32 k;
        for (uint256 i; i < 4; i++) {
            for (uint256 j = i + 1; j < 4; j++) {
                this.sparN(rr[i], rr[j], 170, uint32(0x8B0B + (k++) * 0x111));
            }
        }
        // held-out opponents: classic pair-sparred couple, never met rr[]
        uint256[2] memory ho = [uint256(9210), 9211];
        this.trainSolo(ho[0], uint32(uint256(keccak256(abi.encode("ho", 0)))));
        this.trainSolo(ho[1], uint32(uint256(keccak256(abi.encode("ho", 1)))));
        this.spar(ho[0], ho[1], 0x9C9C);

        uint16 wins;
        uint32 duels;
        uint16 races;
        for (uint256 i; i < 4; i++) {
            // rr brain fast vs held-out slow, and roles swapped
            (uint16 w1, uint32 d1,,) =
                this.duelSeries(rr[i], ho[i % 2], true, uint32(0xE11E + i * 17));
            (uint16 w2, uint32 d2,,) =
                this.duelSeries(ho[(i + 1) % 2], rr[i], true, uint32(0xE22E + i * 17));
            wins += w1;          // rr fast vs unseen slow
            wins += w2;          // unseen fast vs rr slow (symmetric check)
            duels += d1 + d2;
            races += RACES * 2;
        }
        console2.log(string.concat(
            "RROBIN fastWins=", vm.toString(wins),
            "/", vm.toString(races),
            " duels=", vm.toString(duels)
        ));
    }

    function test_scuffle_senseOffVsOn() public {
        // 3 independent pairs per arm. OFF pairs are solo-trained only; ON
        // pairs get sparring on top. Separate brains per arm so sparring
        // can't leak into the OFF baseline.
        for (uint32 p = 0; p < 3; p++) {
            uint256[4] memory ids =
                [uint256(9000) + p * 10, 9001 + p * 10, 9002 + p * 10, 9003 + p * 10];
            for (uint256 i; i < 4; i++) {
                this.trainSolo(ids[i], uint32(uint256(keccak256(abi.encode("scuffle", p, i)))));
                uint16 ming = this.soloGreedy(ids[i]);
                console2.log(string.concat(
                    "SOLO id=", vm.toString(ids[i]), " minG=", vm.toString(ming)
                ));
            }
            this.spar(ids[2], ids[3], 0x5A5A + p * 0x101);

            // P1: sparring must not break solo lines
            for (uint256 i = 2; i < 4; i++) {
                uint16 ming = this.soloGreedy(ids[i]);
                console2.log(string.concat(
                    "SOLO-POSTSPAR id=", vm.toString(ids[i]), " minG=", vm.toString(ming)
                ));
            }

            (uint16 wOff, uint32 dOff, uint16 lOff, uint16 cOff) =
                this.duelSeries(ids[0], ids[1], false, 0xF00D + p * 31);
            (uint16 wOn, uint32 dOn, uint16 lOn, uint16 cOn) =
                this.duelSeries(ids[2], ids[3], true, 0xBEE5 + p * 31);
            console2.log(string.concat(
                "ARM pair=", vm.toString(p),
                " sense=off fastWins=", vm.toString(wOff),
                "/", vm.toString(uint256(RACES)),
                " duels=", vm.toString(dOff),
                " fastLostStart=", vm.toString(lOff),
                " fastComebacks=", vm.toString(cOff)
            ));
            console2.log(string.concat(
                "ARM pair=", vm.toString(p),
                " sense=on fastWins=", vm.toString(wOn),
                "/", vm.toString(uint256(RACES)),
                " duels=", vm.toString(dOn),
                " fastLostStart=", vm.toString(lOn),
                " fastComebacks=", vm.toString(cOn)
            ));
        }
    }
}
