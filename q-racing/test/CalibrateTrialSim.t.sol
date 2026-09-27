// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {WorldRegistry} from "../src/WorldRegistry.sol";
import {CampaignLib} from "../src/CampaignLib.sol";
import {TrackData} from "../script/TrackData.sol";

/// @title CalibrateTrialSim — the TIME_BAR DIFFICULTY-RANGE tool (research harness)
/// @notice Owner 2026-09-27: "a floor would need to be simulated against so we
///         can provide a range of difficulty". A poster runs this OFF-CHAIN for
///         their trial track + ModeSpec and picks a bar from the printed bands;
///         on-chain, InvertedGhost only enforces the cheap sanity band
///         (CampaignLib.barSane). Sims profile only (heavy):
///
///   FOUNDRY_PROFILE=sims forge test --match-path test/CalibrateTrialSim.t.sol -vv
///
/// It runs the finding-#32 GRIND protocol (research/neural-brain-v1.md): every
/// arm takes CAL_ATTEMPTS full Trials (8 eval races at eps 4, the exact
/// CampaignLib.trialCfg the live trial uses, seeds rotating per attempt — the
/// adversarial grinder's view) and records the distribution of meanX10:
///   BLIND     — an untrained brain (the "stuck car" floor);
///   MEMORIZER — a brain trained hard on ONE non-trial track (the first rung):
///               the #32 memorizer whose luck tail defeats a naive bar;
///   INTENDED  — the reference learner: round-robin through the curriculum rungs
///               (swap in your own curriculum via CAL_RUNGS_HEX);
///   ORACLE    — trained directly ON the trial layout: the practical best any
///               curriculum can approach (bars beyond it are near-impossible).
///
/// Bands (racing: lower meanX10 is better; EVENT_COUNT is mirrored):
///   TRIVIAL   bar >= blindBest         — an untrained car can pass by luck: reject
///   EASY      [memBest, blindBest)     — a memorizer can grind through
///   MEDIUM    [refWorst, memBest)      — GRIND-PROOF: memorizer 0/N, reference N/N
///             (empty if refWorst >= memBest — no clean separation found)
///   HARD      [refBest, min(refWorst,memBest)) — the reference passes sometimes
///   BRUTAL    [oracleBest, refBest)    — beyond the reference curriculum
///   (below oracleBest: practically impossible; below par*10/vmax: rejected on-chain)
///
/// Inputs (env, all optional; defaults = QMGOO-family tracks):
///   CAL_TRIAL_HEX, CAL_W, CAL_H   trial track tiles + dims
///   CAL_RUNGS_HEX                 comma-separated rung tiles (same dims as the trial)
///   CAL_DNF (100) CAL_MAXTICKS (60) CAL_KIND (0 tabular) CAL_ATTEMPTS (16)
///   CAL_MEM_RACES (320) CAL_REF_RACES (320)
///   ModeSpec: edit _mode() below for mode worlds.
contract CalibrateTrialSim is Test {
    TrackManager tm;
    QRaceEngine engine;
    uint256 trial;
    uint256[] rungs;
    uint16 dnf;
    uint16 maxTicks;
    uint8 kind;
    uint32 attempts;
    uint256 nextCar = 0xCA11B000;

    function _mode() internal pure returns (WorldRegistry.ModeSpec memory m) {
        // all-zero = FINISH_ORDER racing. Set fields here to calibrate a mode world.
    }

    function setUp() public {
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        tm.setAuthor(address(this), true);
        engine.setCaller(address(this), true);

        (uint8 w, uint8 h, bytes memory q) = TrackData.QMGOO();
        bytes memory trialTiles = vm.envOr("CAL_TRIAL_HEX", _flip(q, 20));
        w = uint8(vm.envOr("CAL_W", uint256(w)));
        h = uint8(vm.envOr("CAL_H", uint256(h)));
        trial = tm.addTrack(w, h, trialTiles);

        bytes[] memory def = new bytes[](3);
        def[0] = q;
        def[1] = _flip(q, 21);
        def[2] = _flip(q, 150);
        bytes[] memory rt = vm.envOr("CAL_RUNGS_HEX", ",", def);
        for (uint256 i; i < rt.length; i++) rungs.push(tm.addTrack(w, h, rt[i]));

        dnf = uint16(vm.envOr("CAL_DNF", uint256(100)));
        maxTicks = uint16(vm.envOr("CAL_MAXTICKS", uint256(60)));
        kind = uint8(vm.envOr("CAL_KIND", uint256(0)));
        attempts = uint32(vm.envOr("CAL_ATTEMPTS", uint256(16)));
    }

    function _flip(bytes memory t, uint256 i) internal pure returns (bytes memory c) {
        c = bytes.concat(t);
        c[i] = 0x10;
    }

    function _newCar() internal returns (uint256 id) {
        id = nextCar++;
        engine.setBrainKind(id, kind, uint32(id));
    }

    function _trainOn(uint256 car, uint256 track, uint32 from, uint32 n) internal {
        uint256[] memory ids = new uint256[](1);
        ids[0] = car;
        WorldRegistry.ModeSpec memory m = _mode();
        for (uint32 i; i < n; i++) {
            engine.runRace(address(this), ids, track, CampaignLib.trainCfg(from + i, uint32(car), kind, m));
        }
    }

    /// One arm's grind distribution: `attempts` Trials, rotating seeds.
    function _grind(uint256 car, uint32 salt) internal returns (uint32[] memory means) {
        means = new uint32[](attempts);
        uint256[] memory ids = new uint256[](1);
        ids[0] = car;
        WorldRegistry.ModeSpec memory m = _mode();
        for (uint32 a; a < attempts; a++) {
            uint32 base = uint32(uint256(keccak256(abi.encodePacked("CAL", salt, a))));
            uint32 total;
            for (uint256 r; r < 8; r++) {
                uint32 seed;
                unchecked {
                    seed = base + uint32(r * 977);
                }
                (, bool fin, uint16 steps) =
                    engine.runRace(address(this), ids, trial, CampaignLib.trialCfg(maxTicks, kind, seed, m));
                total += CampaignLib.raceScore(engine, address(this), m, fin, steps, dnf);
            }
            means[a] = total * 10 / 8;
        }
    }

    /// Racing: best = min, worst = max. EVENT_COUNT: mirrored.
    function _bestWorst(uint32[] memory xs) internal pure returns (uint32 best, uint32 worst) {
        bool more = _mode().winCondition == 2;
        best = xs[0];
        worst = xs[0];
        for (uint256 i = 1; i < xs.length; i++) {
            if (more ? xs[i] > best : xs[i] < best) best = xs[i];
            if (more ? xs[i] < worst : xs[i] > worst) worst = xs[i];
        }
    }

    function _log(string memory arm, uint32[] memory xs) internal pure returns (uint32 best, uint32 worst) {
        (best, worst) = _bestWorst(xs);
        console2.log(arm, "best/worst meanX10", best, worst);
    }

    function test_calibrate() public {
        uint32 memRaces = uint32(vm.envOr("CAL_MEM_RACES", uint256(320)));
        uint32 refRaces = uint32(vm.envOr("CAL_REF_RACES", uint256(320)));

        uint32[] memory blindXs = _grind(_newCar(), 1);
        (uint32 blindBest,) = _log("BLIND    ", blindXs);

        uint256 mem = _newCar();
        _trainOn(mem, rungs[0], 0, memRaces);
        uint32[] memory memXs = _grind(mem, 2);
        (uint32 memBest,) = _log("MEMORIZER", memXs);

        uint256 ref = _newCar();
        uint32 done;
        uint32 per = refRaces / uint32(rungs.length);
        for (uint256 i; i < rungs.length; i++) {
            _trainOn(ref, rungs[i], done, per);
            done += per;
        }
        uint32[] memory refXs = _grind(ref, 3);
        (uint32 refBest, uint32 refWorst) = _log("INTENDED ", refXs);

        uint256 orc = _newCar();
        _trainOn(orc, trial, 0, refRaces);
        uint32[] memory orcXs = _grind(orc, 4);
        (uint32 orcBest,) = _log("ORACLE   ", orcXs);

        (, , uint16 par, bytes memory tiles,,) = tm.getTrack(trial);
        uint256 vmax = CampaignLib.maxTileSpeed(tiles);
        console2.log("on-chain sanity band: bar >=", (uint256(par) * 10 + vmax - 1) / vmax, "and <", uint256(dnf) * 10);
        if (_mode().winCondition == 2) {
            console2.log("EVENT_COUNT world: bands are mirrored (bar is a MINIMUM tally*10)");
        }
        console2.log("TRIVIAL (reject)  bar >=", blindBest);
        console2.log("EASY              from", memBest, "to", blindBest);
        if (refWorst < memBest) console2.log("MEDIUM grind-proof from", refWorst, "to", memBest);
        else console2.log("MEDIUM grind-proof: EMPTY (reference worst", refWorst, ">= memorizer best)");
        uint32 hardTop = refWorst < memBest ? refWorst : memBest;
        if (refBest < hardTop) console2.log("HARD              from", refBest, "to", hardTop);
        else console2.log("HARD: EMPTY (the memorizer is at least as good as the reference learner)");
        console2.log("BRUTAL            from", orcBest, "to", refBest);

        // PASS-RATE GRID (the grind view): for bars from the on-chain floor to the
        // DNF ceiling, how many of N attempts each arm passes. A bar is grind-
        // proof against an arm only if that arm passes 0/N.
        uint256 lo = (uint256(par) * 10 + vmax - 1) / vmax;
        uint256 hi = uint256(dnf) * 10;
        console2.log("PASS RATES of", attempts, "attempts: bar | blind | memorizer | intended | oracle");
        for (uint256 i; i <= 10; i++) {
            uint32 bar = uint32(lo + (hi - 1 - lo) * i / 10);
            console2.log(
                string.concat(
                    vm.toString(bar), " | ", vm.toString(_passes(blindXs, bar)), " | ",
                    vm.toString(_passes(memXs, bar)), " | ", vm.toString(_passes(refXs, bar)), " | ",
                    vm.toString(_passes(orcXs, bar))
                )
            );
        }
        assertGt(uint256(1), 0, "apparatus");
    }

    function _passes(uint32[] memory xs, uint32 bar) internal pure returns (uint256 n) {
        WorldRegistry.ModeSpec memory m = _mode();
        for (uint256 i; i < xs.length; i++) if (CampaignLib.passesBar(m, xs[i], bar)) n++;
    }
}
